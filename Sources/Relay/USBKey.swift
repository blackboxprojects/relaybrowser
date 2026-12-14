import CommonCrypto
import CryptoKit
import Foundation
import IOKit.hid

// Fork: a security key over USB, spoken to by Relay itself.
//
// macOS hands a browser's passkey and security-key requests to its own
// sheet only when the app carries Apple's browser entitlement (see
// Passkeys.swift and Preferences.entitledToPasskeys). A build made on your
// own Mac is signed ad hoc and has none, so every request was refused at
// once and a sign-in that wants a key went round in circles (Microsoft's,
// reported 14 Dec 2026).
//
// A key on USB needs none of that: it is a HID device anyone may open, and
// what a browser says to it is public (FIDO's CTAP 2). Chrome and Firefox
// carry it themselves on the Mac, and in a build without the entitlement so
// does Relay: the packets (CTAPHID), the commands in CBOR, the PIN handed
// over under a key agreed with the device, never in the clear.
//
// What it does: sign in with a key and make a credential on one, with the
// key's PIN where the site or the key wants you verified. What it doesn't:
// keys over NFC or Bluetooth, keys that only speak U2F, setting or changing
// a PIN, and the PRF extension.

// MARK: - CBOR

/// CBOR as a key speaks it: whole numbers, bytes, text, lists, maps, true,
/// false and nothing. Written in CTAP's canonical form.
indirect enum KeyCBOR {
    case uint(UInt64)
    /// -1 - n.
    case nint(UInt64)
    case bytes(Data)
    case text(String)
    case array([KeyCBOR])
    case map([(KeyCBOR, KeyCBOR)])
    case bool(Bool)
    case null

    static func int(_ value: Int) -> KeyCBOR { value >= 0 ? .uint(UInt64(value)) : .nint(UInt64(-1 - value)) }

    var int: Int? {
        switch self {
        case .uint(let n): return n <= UInt64(Int.max) ? Int(n) : nil
        case .nint(let n): return n < UInt64(Int.max) ? -1 - Int(n) : nil
        default: return nil
        }
    }
    var data: Data? { if case .bytes(let d) = self { return d } else { return nil } }
    var string: String? { if case .text(let s) = self { return s } else { return nil } }
    var list: [KeyCBOR]? { if case .array(let a) = self { return a } else { return nil } }
    var flag: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    var pairs: [(KeyCBOR, KeyCBOR)]? { if case .map(let m) = self { return m } else { return nil } }

    subscript(key: Int) -> KeyCBOR? { pairs?.first { $0.0.int == key }?.1 }
    subscript(key: String) -> KeyCBOR? { pairs?.first { $0.0.string == key }?.1 }

    private static func head(_ major: UInt8, _ n: UInt64) -> Data {
        let top = major << 5
        if n < 24 { return Data([top | UInt8(n)]) }
        if n <= 0xFF { return Data([top | 24, UInt8(n)]) }
        if n <= 0xFFFF { return Data([top | 25, UInt8(n >> 8), UInt8(n & 0xFF)]) }
        if n <= 0xFFFF_FFFF { return Data([top | 26] + (0..<4).map { UInt8((n >> (8 * (3 - $0))) & 0xFF) }) }
        return Data([top | 27] + (0..<8).map { UInt8((n >> (8 * (7 - UInt64($0)))) & 0xFF) })
    }

    var encoded: Data {
        switch self {
        case .uint(let n): return KeyCBOR.head(0, n)
        case .nint(let n): return KeyCBOR.head(1, n)
        case .bytes(let d): return KeyCBOR.head(2, UInt64(d.count)) + d
        case .text(let s): let d = Data(s.utf8); return KeyCBOR.head(3, UInt64(d.count)) + d
        case .array(let a): return a.reduce(KeyCBOR.head(4, UInt64(a.count))) { $0 + $1.encoded }
        case .map(let m):
            // CTAP's order: the kind of key, then the shorter, then by bytes.
            let sorted = m.map { (key: $0.0.encoded, value: $0.1.encoded) }.sorted { a, b in
                let ka = a.key[a.key.startIndex] >> 5, kb = b.key[b.key.startIndex] >> 5
                if ka != kb { return ka < kb }
                if a.key.count != b.key.count { return a.key.count < b.key.count }
                return a.key.lexicographicallyPrecedes(b.key)
            }
            return sorted.reduce(KeyCBOR.head(5, UInt64(m.count))) { $0 + $1.key + $1.value }
        case .bool(let b): return Data([b ? 0xF5 : 0xF4])
        case .null: return Data([0xF6])
        }
    }

    /// One value, and nothing after it.
    static func decode(_ data: Data) -> KeyCBOR? {
        var reader = Reader(bytes: [UInt8](data))
        guard let value = reader.value(depth: 0), reader.at == reader.bytes.count else { return nil }
        return value
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0

        mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard count >= 0, at + count <= bytes.count else { return nil }
            defer { at += count }
            return bytes[at..<at + count]
        }

        mutating func value(depth: Int) -> KeyCBOR? {
            guard depth < 16, let first = take(1)?.first else { return nil }
            let major = first >> 5, low = first & 0x1F
            if major == 7 {
                switch low {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22, 23: return .null
                // Floats: none in what a key says that matters here.
                case 25: return take(2) == nil ? nil : .null
                case 26: return take(4) == nil ? nil : .null
                case 27: return take(8) == nil ? nil : .null
                default: return nil
                }
            }
            var n: UInt64
            switch low {
            case 0..<24: n = UInt64(low)
            case 24, 25, 26, 27:
                guard let more = take(1 << (Int(low) - 24)) else { return nil }
                n = more.reduce(0) { $0 << 8 | UInt64($1) }
            default: return nil
            }
            switch major {
            case 0: return .uint(n)
            case 1: return .nint(n)
            case 2:
                guard n <= UInt64(bytes.count), let raw = take(Int(n)) else { return nil }
                return .bytes(Data(raw))
            case 3:
                guard n <= UInt64(bytes.count), let raw = take(Int(n)), let text = String(bytes: raw, encoding: .utf8) else { return nil }
                return .text(text)
            case 4:
                guard n <= UInt64(bytes.count) else { return nil }
                var items: [KeyCBOR] = []
                for _ in 0..<Int(n) {
                    guard let item = value(depth: depth + 1) else { return nil }
                    items.append(item)
                }
                return .array(items)
            case 5:
                guard n <= UInt64(bytes.count) else { return nil }
                var items: [(KeyCBOR, KeyCBOR)] = []
                for _ in 0..<Int(n) {
                    guard let key = value(depth: depth + 1), let item = value(depth: depth + 1) else { return nil }
                    items.append((key, item))
                }
                return .map(items)
            case 6: return value(depth: depth + 1)
            default: return nil
            }
        }
    }
}

// MARK: - packets

/// CTAPHID: a message cut into the 64-byte reports a key takes, and put
/// back together from the ones it sends.
enum CTAPHID {
    static let broadcast: UInt32 = 0xFFFF_FFFF
    static let initialize: UInt8 = 0x06
    static let cbor: UInt8 = 0x10
    static let cancel: UInt8 = 0x11
    static let keepalive: UInt8 = 0x3B
    static let error: UInt8 = 0x3F

    static func packets(channel: UInt32, command: UInt8, payload: Data, size: Int = 64) -> [Data] {
        let cid = Data((0..<4).map { UInt8((channel >> (8 * (3 - UInt32($0)))) & 0xFF) })
        var first = cid + Data([command | 0x80, UInt8((payload.count >> 8) & 0xFF), UInt8(payload.count & 0xFF)])
        var rest = payload
        let head = rest.prefix(size - 7)
        first += head
        rest = rest.dropFirst(head.count)
        first += Data(count: size - first.count)
        var out = [first]
        var sequence: UInt8 = 0
        while !rest.isEmpty {
            let part = rest.prefix(size - 5)
            var packet = cid + Data([sequence]) + part
            packet += Data(count: size - packet.count)
            out.append(packet)
            rest = rest.dropFirst(part.count)
            sequence += 1
        }
        return out
    }

    /// A message as its reports come in, for one channel.
    struct Assembly {
        let channel: UInt32
        private var command: UInt8?
        private var wanted = 0
        private var payload = Data()
        private var sequence: UInt8 = 0

        init(channel: UInt32) { self.channel = channel }

        /// The whole message once its last report is in.
        mutating func take(_ packet: Data) -> (command: UInt8, payload: Data)? {
            let bytes = [UInt8](packet)
            guard bytes.count >= 5 else { return nil }
            let cid = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard cid == channel else { return nil }
            if bytes[4] & 0x80 != 0 {
                guard bytes.count >= 7 else { return nil }
                command = bytes[4] & 0x7F
                wanted = Int(bytes[5]) << 8 | Int(bytes[6])
                payload = Data(bytes[7...].prefix(wanted))
                sequence = 0
            } else {
                guard command != nil, bytes[4] == sequence else { return nil }
                payload += Data(bytes[5...].prefix(wanted - payload.count))
                sequence += 1
            }
            guard let done = command, payload.count >= wanted else { return nil }
            command = nil
            return (done, payload)
        }
    }
}

// MARK: - what goes wrong

enum USBKeyError: Error, Equatable {
    /// The key's own answer to a command (CTAP2 status).
    case status(UInt8)
    /// You said no, or the page let go.
    case cancelled
    /// No key showed up.
    case noKey
    /// The key can't do what was asked; the words are for you.
    case unable(String)
    /// The reports stopped, or made no sense.
    case link(String)

    static let credentialExcluded: UInt8 = 0x19
    static let keepaliveCancel: UInt8 = 0x2D
    static let noCredentials: UInt8 = 0x2E
    static let pinInvalid: UInt8 = 0x31
    static let pinBlocked: UInt8 = 0x32
    static let pinAuthInvalid: UInt8 = 0x33
    static let pinAuthBlocked: UInt8 = 0x34
    static let pinNotSet: UInt8 = 0x35
}

/// A key, by whatever carries the commands: the real one over HID, a made
/// up one in a test.
protocol USBKeyLink: AnyObject {
    /// One CTAP2 command and its answer. `waiting` hears true while the key
    /// wants a touch. Throws `USBKeyError.status` for anything but success.
    func send(_ command: UInt8, _ body: KeyCBOR?, waiting: (Bool) -> Void) throws -> KeyCBOR?
    /// From any thread: the command under way is called off.
    func cancel()
}

// MARK: - over HID

final class HIDKeyLink: USBKeyLink {
    private let device: IOHIDDevice
    private let size: Int
    private let buffer: UnsafeMutablePointer<UInt8>
    private var channel = CTAPHID.broadcast
    private var inbox: [Data] = []
    private let lock = NSLock()
    private var called = false
    private var open = false

    /// The FIDO keys plugged in now.
    static func devices() -> [IOHIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDDeviceUsagePageKey: 0xF1D0, kIOHIDDeviceUsageKey: 0x01] as CFDictionary)
        guard let found = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
        return Array(found)
    }

    static func name(of device: IOHIDDevice) -> String {
        IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Security key"
    }

    /// On the thread that will talk to it: its reports come in on that
    /// thread's run loop.
    init(_ device: IOHIDDevice) throws {
        self.device = device
        let reported = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? 64
        size = max(8, min(reported, 64))
        buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        let opened = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else {
            buffer.deallocate()
            throw USBKeyError.link("The key couldn't be opened (\(String(opened, radix: 16))).")
        }
        open = true
        IOHIDDeviceRegisterInputReportCallback(device, buffer, size, { context, _, _, _, _, report, length in
            guard let context else { return }
            let link = Unmanaged<HIDKeyLink>.fromOpaque(context).takeUnretainedValue()
            link.inbox.append(Data(bytes: report, count: length))
            CFRunLoopStop(CFRunLoopGetCurrent())
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        try begin()
    }

    deinit { close() }

    func close() {
        guard open else { return }
        open = false
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceRegisterInputReportCallback(device, buffer, size, nil, nil)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        buffer.deallocate()
    }

    func cancel() {
        lock.lock()
        called = true
        lock.unlock()
    }

    private var isCalledOff: Bool {
        lock.lock()
        defer { lock.unlock() }
        return called
    }

    private func write(_ packet: Data) throws {
        let result = packet.withUnsafeBytes { raw in
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, raw.bindMemory(to: UInt8.self).baseAddress!, packet.count)
        }
        guard result == kIOReturnSuccess else { throw USBKeyError.link("The key stopped listening (\(String(result, radix: 16))).") }
    }

    /// The next report, or nil when none came in time.
    private func read(within seconds: TimeInterval) -> Data? {
        let until = Date().addingTimeInterval(seconds)
        while inbox.isEmpty, Date() < until {
            CFRunLoopRunInMode(.defaultMode, min(0.1, max(0.01, until.timeIntervalSinceNow)), true)
        }
        return inbox.isEmpty ? nil : inbox.removeFirst()
    }

    /// A channel of Relay's own on the key.
    private func begin() throws {
        var nonce = Data(count: 8)
        _ = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 8, $0.baseAddress!) }
        for packet in CTAPHID.packets(channel: CTAPHID.broadcast, command: CTAPHID.initialize, payload: nonce, size: size) {
            try write(packet)
        }
        var assembly = CTAPHID.Assembly(channel: CTAPHID.broadcast)
        let until = Date().addingTimeInterval(3)
        while Date() < until {
            guard let packet = read(within: 0.5), let message = assembly.take(packet) else { continue }
            guard message.command == CTAPHID.initialize, message.payload.count >= 17, message.payload.prefix(8) == nonce else { continue }
            let bytes = [UInt8](message.payload)
            channel = bytes[8..<12].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            // The key says whether it takes CTAP2's commands at all.
            guard bytes[16] & 0x04 != 0 else { throw USBKeyError.unable("This key only speaks the older U2F, which Relay doesn't.") }
            return
        }
        throw USBKeyError.link("The key didn't answer.")
    }

    func send(_ command: UInt8, _ body: KeyCBOR?, waiting: (Bool) -> Void) throws -> KeyCBOR? {
        inbox.removeAll()
        let payload = Data([command]) + (body?.encoded ?? Data())
        for packet in CTAPHID.packets(channel: channel, command: CTAPHID.cbor, payload: payload, size: size) { try write(packet) }
        var assembly = CTAPHID.Assembly(channel: channel)
        var toldToStop = false
        // A key waiting on a touch says so several times a second; one that
        // says nothing for this long has gone.
        var quietUntil = Date().addingTimeInterval(10)
        let until = Date().addingTimeInterval(120)
        while true {
            if !toldToStop, isCalledOff || Date() > until {
                toldToStop = true
                quietUntil = Date().addingTimeInterval(3)
                for packet in CTAPHID.packets(channel: channel, command: CTAPHID.cancel, payload: Data(), size: size) { try? write(packet) }
            }
            guard Date() < quietUntil else {
                throw toldToStop ? USBKeyError.cancelled : USBKeyError.link("The key stopped answering.")
            }
            guard let packet = read(within: 0.2), let message = assembly.take(packet) else { continue }
            quietUntil = Date().addingTimeInterval(toldToStop ? 3 : 10)
            switch message.command {
            case CTAPHID.keepalive:
                waiting(message.payload.first == 2)
            case CTAPHID.error:
                throw USBKeyError.link("The key refused the message (\(message.payload.first ?? 0)).")
            case CTAPHID.cbor:
                guard let status = message.payload.first else { throw USBKeyError.link("An empty answer.") }
                if status == USBKeyError.keepaliveCancel || (toldToStop && status != 0) { throw USBKeyError.cancelled }
                guard status == 0 else { throw USBKeyError.status(status) }
                let rest = message.payload.dropFirst()
                if rest.isEmpty { return nil }
                guard let value = KeyCBOR.decode(Data(rest)) else { throw USBKeyError.link("An answer that couldn't be read.") }
                return value
            default:
                continue
            }
        }
    }
}

// MARK: - the PIN, under a key agreed with the device

/// CTAP's two ways of keeping a PIN and its token from the wire.
struct KeyPINProtocol {
    let version: Int
    private let own: P256.KeyAgreement.PrivateKey
    /// What both ends derive: for encrypting, and (version 2) for signing.
    private let secret: Data

    /// `peer`: the key's half, as getKeyAgreement gives it (a COSE key).
    init?(version: Int, peer: KeyCBOR, own: P256.KeyAgreement.PrivateKey = .init()) {
        guard version == 1 || version == 2, let x = peer[-2]?.data, let y = peer[-3]?.data, x.count == 32, y.count == 32,
              let theirs = try? P256.KeyAgreement.PublicKey(x963Representation: Data([4]) + x + y),
              let shared = try? own.sharedSecretFromKeyAgreement(with: theirs)
        else { return nil }
        self.version = version
        self.own = own
        let z = shared.withUnsafeBytes { Data($0) }
        if version == 1 {
            secret = Data(SHA256.hash(data: z))
        } else {
            let salt = Data(count: 32)
            let hmac = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: z), salt: salt, info: Data("CTAP2 HMAC key".utf8), outputByteCount: 32)
            let aes = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: z), salt: salt, info: Data("CTAP2 AES key".utf8), outputByteCount: 32)
            secret = hmac.withUnsafeBytes { Data($0) } + aes.withUnsafeBytes { Data($0) }
        }
    }

    /// Relay's half, for the key.
    var agreement: KeyCBOR {
        let raw = own.publicKey.x963Representation
        return .map([(.int(1), .int(2)), (.int(3), .int(-25)), (.int(-1), .int(1)),
                     (.int(-2), .bytes(raw.subdata(in: 1..<33))), (.int(-3), .bytes(raw.subdata(in: 33..<65)))])
    }

    private var aesKey: Data { version == 1 ? secret : secret.suffix(32) }

    static func aes(_ operation: Int, key: Data, iv: Data, _ input: Data) -> Data? {
        guard input.count % kCCBlockSizeAES128 == 0, iv.count == kCCBlockSizeAES128 else { return nil }
        var out = Data(count: input.count)
        var moved = 0
        let size = out.count
        let status = out.withUnsafeMutableBytes { outBytes in
            input.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), 0, keyBytes.baseAddress, key.count,
                                ivBytes.baseAddress, inBytes.baseAddress, input.count, outBytes.baseAddress, size, &moved)
                    }
                }
            }
        }
        return status == kCCSuccess && moved == input.count ? out : nil
    }

    func encrypt(_ plain: Data) -> Data? {
        if version == 1 { return KeyPINProtocol.aes(kCCEncrypt, key: aesKey, iv: Data(count: 16), plain) }
        var iv = Data(count: 16)
        _ = iv.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        return KeyPINProtocol.aes(kCCEncrypt, key: aesKey, iv: iv, plain).map { iv + $0 }
    }

    func decrypt(_ sealed: Data) -> Data? {
        if version == 1 { return KeyPINProtocol.aes(kCCDecrypt, key: aesKey, iv: Data(count: 16), sealed) }
        guard sealed.count > 16 else { return nil }
        return KeyPINProtocol.aes(kCCDecrypt, key: aesKey, iv: Data(sealed.prefix(16)), Data(sealed.dropFirst(16)))
    }

    /// What proves a request came from whoever holds the token.
    static func sign(version: Int, token: Data, _ message: Data) -> Data {
        let mac = Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: token)))
        return version == 1 ? mac.prefix(16) : mac
    }

    /// A PIN as the key hashes it: the first half of its SHA-256.
    static func hash(pin: String) -> Data {
        Data(SHA256.hash(data: Data(pin.precomposedStringWithCanonicalMapping.utf8))).prefix(16)
    }
}

// MARK: - a sign-in or a new credential

struct USBKeyRequest {
    enum Kind { case get, create }
    var kind: Kind
    var rp: String
    /// SHA-256 of the client data the site will be shown.
    var clientDataHash: Data
    /// "required", "preferred" or "discouraged".
    var verification = "preferred"
    /// Sign-in: the credentials the site will take; none for any on the key.
    var allow: [Data] = []
    // A new credential.
    var userID = Data()
    var userName = ""
    var userDisplay = ""
    var algorithms: [Int] = [-7]
    var exclude: [Data] = []
    /// "required", "preferred" or "discouraged".
    var residentKey = "discouraged"
    /// "none" leaves the key's make and batch out of what the site gets.
    var attestation = "none"
}

enum USBKeyResult {
    case signed(id: Data, authenticatorData: Data, signature: Data, user: Data?)
    case made(id: Data, attestationObject: Data)
}

/// What you are shown and asked while a key works. Called from the thread
/// talking to the key, which waits for the answers.
protocol USBKeyAsker: AnyObject {
    func show(_ state: USBKeyState)
    /// Your PIN, or nil for no. `wrong`: the one before was. `left`: tries
    /// before the key locks, where it says.
    func pin(wrong: Bool, left: Int?) -> String?
    /// Which of the accounts on the key, or nil for no.
    func pick(_ accounts: [String]) -> Int?
}

enum USBKeyState: Equatable {
    case working, touch, done
}

/// One ceremony with one key.
final class USBKeyClient {
    private let link: USBKeyLink
    private weak var asker: USBKeyAsker?
    private var called = false
    private let lock = NSLock()

    init(link: USBKeyLink, asker: USBKeyAsker?) {
        self.link = link
        self.asker = asker
    }

    func cancel() {
        lock.lock()
        called = true
        lock.unlock()
        link.cancel()
    }

    private var isCalledOff: Bool {
        lock.lock()
        defer { lock.unlock() }
        return called
    }

    /// What the key says of itself.
    struct Info {
        var versions: [String] = []
        var options: [String: Bool] = [:]
        var protocols: [Int] = []
        var maxMessage = 1024
        var maxListed: Int?

        init(_ value: KeyCBOR?) {
            versions = value?[1]?.list?.compactMap(\.string) ?? []
            for (key, on) in value?[4]?.pairs ?? [] { if let key = key.string, let on = on.flag { options[key] = on } }
            protocols = value?[6]?.list?.compactMap(\.int) ?? []
            maxMessage = value?[5]?.int ?? 1024
            maxListed = value?[7]?.int
        }

        var hasPIN: Bool { options["clientPin"] == true }
        /// The newer way to a token, tied to the site and to what it is for.
        var permissions: Bool { options["pinUvAuthToken"] == true }
        var alwaysVerifies: Bool { options["alwaysUv"] == true }
    }

    func info() throws -> Info { Info(try link.send(0x04, nil, waiting: { _ in })) }

    func run(_ request: USBKeyRequest) throws -> USBKeyResult {
        asker?.show(.working)
        let info = try info()
        guard info.versions.contains(where: { $0.hasPrefix("FIDO_2") }) else {
            throw USBKeyError.unable("This key only speaks the older U2F, which Relay doesn't.")
        }
        var token: (version: Int, value: Data)?
        if try needsPIN(request, info) { token = try pinToken(for: request, info) }
        if isCalledOff { throw USBKeyError.cancelled }
        switch request.kind {
        case .get: return try assert(request, info, token)
        case .create: return try make(request, info, token)
        }
    }

    /// Whether you are asked for the PIN: the site wants you verified, or
    /// the key does before it will do this.
    private func needsPIN(_ request: USBKeyRequest, _ info: Info) throws -> Bool {
        let wanted = request.verification
        if !info.hasPIN {
            // A key that checks a finger does it itself (see `options`).
            if info.options["uv"] == true { return false }
            if wanted == "required" || info.alwaysVerifies {
                throw USBKeyError.unable("This site needs your key's PIN, and the key has none yet. Set one in the key's own app, then try again.")
            }
            return false
        }
        if info.alwaysVerifies || wanted == "required" { return true }
        switch request.kind {
        case .get: return wanted == "preferred"
        case .create:
            // A key with a PIN makes nothing without it, save where it says
            // it will and nothing is stored on it.
            if wanted == "preferred" || request.residentKey != "discouraged" { return true }
            return info.options["makeCredUvNotRqd"] != true
        }
    }

    private func pinToken(for request: USBKeyRequest, _ info: Info) throws -> (version: Int, value: Data) {
        // The key lists them in the order it prefers; the first Relay has.
        guard let version = info.protocols.first(where: { $0 == 1 || $0 == 2 }) ?? (info.protocols.isEmpty ? 1 : nil) else {
            throw USBKeyError.unable("This key keeps its PIN in a way Relay doesn't know.")
        }
        var wrong = false
        while true {
            let left = (try? link.send(0x06, .map([(.int(1), .int(version)), (.int(2), .int(1))]), waiting: { _ in }))?[3]?.int
            if left == 0 { throw USBKeyError.status(USBKeyError.pinBlocked) }
            guard let pin = asker?.pin(wrong: wrong, left: wrong || (left ?? 8) < 4 ? left : nil), !isCalledOff else { throw USBKeyError.cancelled }
            asker?.show(.working)
            let count = pin.precomposedStringWithCanonicalMapping.utf8.count
            guard pin.unicodeScalars.count >= 4, count <= 63 else { wrong = true; continue }
            guard let peer = try link.send(0x06, .map([(.int(1), .int(version)), (.int(2), .int(2))]), waiting: { _ in })?[1],
                  let shared = KeyPINProtocol(version: version, peer: peer),
                  let sealed = shared.encrypt(KeyPINProtocol.hash(pin: pin))
            else { throw USBKeyError.link("The key and Relay couldn't agree on a key.") }
            var ask: [(KeyCBOR, KeyCBOR)] = [(.int(1), .int(version)), (.int(3), shared.agreement), (.int(6), .bytes(sealed))]
            if info.permissions {
                // To make a credential, and to look for one already there.
                ask += [(.int(2), .int(9)), (.int(9), .int(request.kind == .create ? 3 : 2)), (.int(10), .text(request.rp))]
            } else {
                ask.append((.int(2), .int(5)))
            }
            do {
                guard let answer = try link.send(0x06, .map(ask), waiting: { _ in })?[2]?.data, let opened = shared.decrypt(answer) else {
                    throw USBKeyError.link("The key gave no token.")
                }
                return (version, opened)
            } catch USBKeyError.status(USBKeyError.pinInvalid) {
                wrong = true
            }
        }
    }

    private static func descriptor(_ id: Data) -> KeyCBOR {
        .map([(.text("id"), .bytes(id)), (.text("type"), .text("public-key"))])
    }

    /// A list of credentials in pieces a key takes in one message.
    static func pieces(_ ids: [Data], limit: Int?, room: Int) -> [[Data]] {
        var out: [[Data]] = []
        var now: [Data] = []
        var size = 0
        for id in ids {
            let cost = id.count + 24
            if !now.isEmpty, now.count >= (limit ?? 8) || size + cost > room {
                out.append(now)
                now = []
                size = 0
            }
            now.append(id)
            size += cost
        }
        if !now.isEmpty { out.append(now) }
        return out
    }

    /// Asked without a touch: which of these the key holds, if any.
    private func held(of ids: [Data], rp: String, hash: Data, _ info: Info, _ token: (version: Int, value: Data)?) throws -> Data? {
        for piece in USBKeyClient.pieces(ids, limit: info.maxListed, room: max(256, info.maxMessage - 320)) {
            var ask: [(KeyCBOR, KeyCBOR)] = [
                (.int(1), .text(rp)), (.int(2), .bytes(hash)), (.int(3), .array(piece.map(USBKeyClient.descriptor))),
                (.int(5), .map([(.text("up"), .bool(false))])),
            ]
            if let token {
                ask += [(.int(6), .bytes(KeyPINProtocol.sign(version: token.version, token: token.value, hash))), (.int(7), .int(token.version))]
            }
            do {
                let answer = try link.send(0x02, .map(ask), waiting: { _ in })
                return answer?[1]?["id"]?.data ?? (piece.count == 1 ? piece[0] : nil)
            } catch USBKeyError.status(USBKeyError.noCredentials) {
                continue
            } catch USBKeyError.status(0x2C) {
                // Too long for this key after all: one by one.
                for id in piece where (try? held(of: [id], rp: rp, hash: hash, info, token)) != nil { return id }
            }
        }
        return nil
    }

    private func touching(_ needed: Bool) { if needed { asker?.show(.touch) } }

    private func assert(_ request: USBKeyRequest, _ info: Info, _ token: (version: Int, value: Data)?) throws -> USBKeyResult {
        var allow = request.allow
        // More than fit in a message: the one this key holds, found first.
        if USBKeyClient.pieces(allow, limit: info.maxListed, room: max(256, info.maxMessage - 320)).count > 1 {
            guard let mine = try held(of: allow, rp: request.rp, hash: request.clientDataHash, info, token) else {
                throw USBKeyError.status(USBKeyError.noCredentials)
            }
            allow = [mine]
        }
        var ask: [(KeyCBOR, KeyCBOR)] = [(.int(1), .text(request.rp)), (.int(2), .bytes(request.clientDataHash))]
        if !allow.isEmpty { ask.append((.int(3), .array(allow.map(USBKeyClient.descriptor)))) }
        if let token {
            ask += [(.int(6), .bytes(KeyPINProtocol.sign(version: token.version, token: token.value, request.clientDataHash))),
                    (.int(7), .int(token.version))]
        } else if info.options["uv"] == true, request.verification != "discouraged" {
            ask.append((.int(5), .map([(.text("uv"), .bool(true))])))
        }
        asker?.show(.touch)
        guard let first = try link.send(0x02, .map(ask), waiting: touching) else { throw USBKeyError.link("The key gave no answer.") }
        var answers = [first]
        let count = first[5]?.int ?? 1
        if count > 1 {
            for _ in 1..<min(count, 24) {
                guard let next = try link.send(0x08, nil, waiting: { _ in }) else { break }
                answers.append(next)
            }
        }
        var chosen = first
        if answers.count > 1 {
            let names = answers.enumerated().map { index, answer in
                answer[4]?["name"]?.string ?? answer[4]?["displayName"]?.string ?? "Account \(index + 1)"
            }
            guard let picked = asker?.pick(names), answers.indices.contains(picked) else { throw USBKeyError.cancelled }
            chosen = answers[picked]
        }
        guard let authData = chosen[2]?.data, let signature = chosen[3]?.data,
              let id = chosen[1]?["id"]?.data ?? (allow.count == 1 ? allow[0] : nil)
        else { throw USBKeyError.link("The key's answer was missing a part.") }
        asker?.show(.done)
        return .signed(id: id, authenticatorData: authData, signature: signature, user: chosen[4]?["id"]?.data)
    }

    private func make(_ request: USBKeyRequest, _ info: Info, _ token: (version: Int, value: Data)?) throws -> USBKeyResult {
        var exclude = request.exclude
        // More than fit: asked quietly, and the key is then handed the one
        // it holds, so it waits for your touch before it says so.
        if USBKeyClient.pieces(exclude, limit: info.maxListed, room: max(256, info.maxMessage - 480)).count > 1 {
            exclude = try held(of: exclude, rp: request.rp, hash: request.clientDataHash, info, token).map { [$0] } ?? []
        }
        var ask: [(KeyCBOR, KeyCBOR)] = [
            (.int(1), .bytes(request.clientDataHash)),
            (.int(2), .map([(.text("id"), .text(request.rp)), (.text("name"), .text(request.rp))])),
            (.int(3), .map([(.text("id"), .bytes(request.userID)), (.text("name"), .text(String(request.userName.prefix(64)))),
                            (.text("displayName"), .text(String(request.userDisplay.prefix(64))))])),
            (.int(4), .array(request.algorithms.map { .map([(.text("alg"), .int($0)), (.text("type"), .text("public-key"))]) })),
        ]
        if !exclude.isEmpty { ask.append((.int(5), .array(exclude.map(USBKeyClient.descriptor)))) }
        // Kept on the key where the site needs it found without naming it,
        // and where it would like that and the key can.
        let stored = request.residentKey == "required" || (request.residentKey == "preferred" && info.options["rk"] == true)
        var options: [(KeyCBOR, KeyCBOR)] = []
        if stored { options.append((.text("rk"), .bool(true))) }
        if let token {
            ask += [(.int(8), .bytes(KeyPINProtocol.sign(version: token.version, token: token.value, request.clientDataHash))),
                    (.int(9), .int(token.version))]
        } else if info.options["uv"] == true, request.verification != "discouraged" {
            options.append((.text("uv"), .bool(true)))
        }
        if !options.isEmpty { ask.append((.int(7), .map(options))) }
        asker?.show(.touch)
        guard let answer = try link.send(0x01, .map(ask), waiting: touching),
              let format = answer[1]?.string, let authData = answer[2]?.data, let statement = answer[3],
              let id = USBKeyClient.credentialID(inAuthenticatorData: authData)
        else { throw USBKeyError.link("The key's answer was missing a part.") }
        // The site's own shape for it, with names where the key has numbers.
        let none = request.attestation == "none"
        let object = KeyCBOR.map([
            (.text("fmt"), .text(none ? "none" : format)),
            (.text("attStmt"), none ? .map([]) : statement),
            (.text("authData"), .bytes(authData)),
        ])
        asker?.show(.done)
        return .made(id: id, attestationObject: object.encoded)
    }

    /// Where a new credential's name is in what the key signed: after the
    /// site's hash, the flags, the count and the key's make.
    static func credentialID(inAuthenticatorData data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 55, bytes[32] & 0x40 != 0 else { return nil }
        let length = Int(bytes[53]) << 8 | Int(bytes[54])
        guard bytes.count >= 55 + length else { return nil }
        return Data(bytes[55..<55 + length])
    }

    /// What you are told when it didn't work, and what the site is.
    static func words(for error: Error) -> (shown: String?, name: String) {
        switch error as? USBKeyError {
        case .status(USBKeyError.credentialExcluded):
            return ("This key is already set up for this account.", "InvalidStateError")
        case .status(USBKeyError.noCredentials):
            return ("This key isn't set up for this site.", "NotAllowedError")
        case .status(USBKeyError.pinBlocked):
            return ("The key's PIN is locked after too many wrong tries. It has to be reset in the key's own app.", "NotAllowedError")
        case .status(USBKeyError.pinAuthBlocked):
            return ("Too many wrong PINs in a row. Take the key out, put it back, and try again.", "NotAllowedError")
        case .status(USBKeyError.pinNotSet):
            return ("This site needs your key's PIN, and the key has none yet. Set one in the key's own app, then try again.", "NotAllowedError")
        case .status(0x28):
            return ("The key is full: it has no room for another account.", "NotAllowedError")
        case .status(0x26):
            return ("This key can't make the kind of credential the site asked for.", "NotSupportedError")
        case .status(0x2F), .status(0x27):
            return (nil, "NotAllowedError")
        case .status(let code):
            return ("The key said no (\(String(code, radix: 16))).", "NotAllowedError")
        case .unable(let text):
            return (text, "NotAllowedError")
        case .link(let text):
            return (text, "NotAllowedError")
        case .noKey:
            return ("No security key was plugged in.", "NotAllowedError")
        case .cancelled, .none:
            return (nil, "NotAllowedError")
        }
    }
}
