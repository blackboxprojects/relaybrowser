import CryptoKit
import XCTest
@testable import Relay

/// Fork: a security key over USB, spoken to by Relay itself (USBKey.swift).
final class USBKeyTests: XCTestCase {
    // MARK: - CBOR

    func testCBORIsWrittenInTheKeysOrder() {
        // Numbers before text, the shorter key first, then by bytes.
        let map = KeyCBOR.map([
            (.text("type"), .text("public-key")), (.text("id"), .bytes(Data([1, 2]))),
            (.int(-2), .int(1)), (.int(10), .int(2)), (.int(1), .int(300)), (.int(-1), .bool(true)),
        ])
        let hex = map.encoded.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hex, "a6" + "0119012c" + "0a02" + "20f5" + "2101" + "626964420102" + "64747970656a" + "7075626c69632d6b6579")
    }

    func testCBORReadsBackWhatItWrote() throws {
        let value = KeyCBOR.map([
            (.int(1), .array([.text("FIDO_2_0"), .text("FIDO_2_1")])),
            (.int(4), .map([(.text("clientPin"), .bool(true)), (.text("rk"), .bool(false))])),
            (.int(5), .int(1200)), (.int(6), .array([.int(2), .int(1)])), (.int(-3), .bytes(Data(repeating: 7, count: 300))),
            (.int(9), .null), (.int(70000), .int(-70000)),
        ])
        let back = try XCTUnwrap(KeyCBOR.decode(value.encoded))
        XCTAssertEqual(back.encoded, value.encoded)
        XCTAssertEqual(back[1]?.list?.compactMap(\.string), ["FIDO_2_0", "FIDO_2_1"])
        XCTAssertEqual(back[4]?["clientPin"]?.flag, true)
        XCTAssertEqual(back[5]?.int, 1200)
        XCTAssertEqual(back[70000]?.int, -70000)
        XCTAssertEqual(back[-3]?.data?.count, 300)
    }

    func testCBORRefusesWhatIsCutShortOrGoesOn() {
        XCTAssertNil(KeyCBOR.decode(Data([0xA1, 0x01])))
        XCTAssertNil(KeyCBOR.decode(Data([0x58, 0x20, 0x00])))
        XCTAssertNil(KeyCBOR.decode(Data([0x01, 0x02])))
        XCTAssertNil(KeyCBOR.decode(Data([0x9F, 0x01, 0xFF])))
        XCTAssertNil(KeyCBOR.decode(Data([0x5B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])))
        XCTAssertNil(KeyCBOR.decode(Data(repeating: 0x81, count: 40) + Data([0x01])))
    }

    // MARK: - packets

    func testAMessageIsCutIntoReportsAndPutBack() throws {
        let payload = Data((0..<200).map { UInt8($0) })
        let packets = CTAPHID.packets(channel: 0x0102_0304, command: CTAPHID.cbor, payload: payload)
        XCTAssertEqual(packets.count, 4)
        XCTAssertTrue(packets.allSatisfy { $0.count == 64 })
        XCTAssertEqual([UInt8](packets[0].prefix(7)), [1, 2, 3, 4, 0x90, 0, 200])
        XCTAssertEqual([UInt8](packets[1].prefix(5)), [1, 2, 3, 4, 0])
        XCTAssertEqual([UInt8](packets[3].prefix(5)), [1, 2, 3, 4, 2])
        var assembly = CTAPHID.Assembly(channel: 0x0102_0304)
        var whole: (command: UInt8, payload: Data)?
        for packet in packets {
            XCTAssertNil(whole)
            whole = assembly.take(packet)
        }
        XCTAssertEqual(whole?.command, CTAPHID.cbor)
        XCTAssertEqual(whole?.payload, payload)
    }

    func testReportsForAnotherChannelOrOutOfTurnAreLeft() {
        let packets = CTAPHID.packets(channel: 7, command: CTAPHID.cbor, payload: Data(repeating: 1, count: 100))
        var other = CTAPHID.Assembly(channel: 8)
        XCTAssertNil(other.take(packets[0]))
        var mine = CTAPHID.Assembly(channel: 7)
        XCTAssertNil(mine.take(packets[1]), "a continuation with nothing begun")
        XCTAssertNil(mine.take(packets[0]))
        XCTAssertNotNil(mine.take(packets[1]))
        // A short one fits in the first report.
        var short = CTAPHID.Assembly(channel: 7)
        let one = CTAPHID.packets(channel: 7, command: CTAPHID.keepalive, payload: Data([2]))
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(short.take(one[0])?.payload, Data([2]))
    }

    // MARK: - the PIN

    private func cose(_ key: P256.KeyAgreement.PublicKey) -> KeyCBOR {
        let raw = key.x963Representation
        return .map([(.int(1), .int(2)), (.int(3), .int(-25)), (.int(-1), .int(1)),
                     (.int(-2), .bytes(raw.subdata(in: 1..<33))), (.int(-3), .bytes(raw.subdata(in: 33..<65)))])
    }

    func testBothEndsAgreeUnderEitherProtocol() throws {
        for version in [1, 2] {
            let key = P256.KeyAgreement.PrivateKey(), relay = P256.KeyAgreement.PrivateKey()
            let ours = try XCTUnwrap(KeyPINProtocol(version: version, peer: cose(key.publicKey), own: relay))
            let theirs = try XCTUnwrap(KeyPINProtocol(version: version, peer: ours.agreement, own: key))
            let hash = KeyPINProtocol.hash(pin: "1234")
            XCTAssertEqual(hash.count, 16)
            let sealed = try XCTUnwrap(ours.encrypt(hash))
            XCTAssertEqual(sealed.count, version == 1 ? 16 : 32)
            XCTAssertNotEqual(sealed.suffix(16), hash)
            XCTAssertEqual(theirs.decrypt(sealed), hash)
            let token = Data(repeating: 9, count: 32)
            XCTAssertEqual(ours.decrypt(try XCTUnwrap(theirs.encrypt(token))), token)
        }
        XCTAssertNil(KeyPINProtocol(version: 3, peer: cose(P256.KeyAgreement.PrivateKey().publicKey)))
        XCTAssertNil(KeyPINProtocol(version: 1, peer: .map([])))
    }

    func testTheFirstProtocolIsTheOneTheStandardWrites() throws {
        // AES-256-CBC with a zero IV over SHA-256 of the shared x, and the
        // first half of an HMAC: checked against CryptoKit and by hand.
        let key = P256.KeyAgreement.PrivateKey(), relay = P256.KeyAgreement.PrivateKey()
        let ours = try XCTUnwrap(KeyPINProtocol(version: 1, peer: cose(key.publicKey), own: relay))
        let z = try key.sharedSecretFromKeyAgreement(with: relay.publicKey).withUnsafeBytes { Data($0) }
        let shared = Data(SHA256.hash(data: z))
        let block = Data(repeating: 0xAB, count: 16)
        XCTAssertEqual(ours.encrypt(block), KeyPINProtocol.aes(0, key: shared, iv: Data(count: 16), block))
        // NIST SP 800-38A, F.2.5: CBC-AES256, first block.
        let nistKey = Data([0x60, 0x3d, 0xeb, 0x10, 0x15, 0xca, 0x71, 0xbe, 0x2b, 0x73, 0xae, 0xf0, 0x85, 0x7d, 0x77, 0x81,
                            0x1f, 0x35, 0x2c, 0x07, 0x3b, 0x61, 0x08, 0xd7, 0x2d, 0x98, 0x10, 0xa3, 0x09, 0x14, 0xdf, 0xf4])
        let plain = Data([0x6b, 0xc1, 0xbe, 0xe2, 0x2e, 0x40, 0x9f, 0x96, 0xe9, 0x3d, 0x7e, 0x11, 0x73, 0x93, 0x17, 0x2a])
        let cipher = Data([0xf5, 0x8c, 0x4c, 0x04, 0xd6, 0xe5, 0xf1, 0xba, 0x77, 0x9e, 0xab, 0xfb, 0x5f, 0x7b, 0xfb, 0xd6])
        XCTAssertEqual(KeyPINProtocol.aes(0, key: nistKey, iv: Data((0..<16).map { UInt8($0) }), plain), cipher)
        let token = Data(repeating: 3, count: 16), message = Data(repeating: 5, count: 32)
        let mac = Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: token)))
        XCTAssertEqual(KeyPINProtocol.sign(version: 1, token: token, message), mac.prefix(16))
        XCTAssertEqual(KeyPINProtocol.sign(version: 2, token: token, message), mac)
    }

    // MARK: - a whole ceremony, with a key made up

    /// Kept for the test: the client only borrows whoever answers it.
    private var askers: [FakeAsker] = []
    private func answering(_ pins: [String]) -> FakeAsker {
        let asker = FakeAsker(pins: pins)
        askers.append(asker)
        return asker
    }

    private func request(_ kind: USBKeyRequest.Kind, verification: String = "required") -> USBKeyRequest {
        var request = USBKeyRequest(kind: kind, rp: "login.example.com", clientDataHash: Data(repeating: 0xC1, count: 32))
        request.verification = verification
        request.userID = Data([1, 2, 3])
        request.userName = "ada@example.com"
        request.userDisplay = "Ada"
        return request
    }

    func testSigningInAsksThePINOnceAndProvesItToTheKey() throws {
        for version in [[2, 1], [1], []] {
            let key = FakeKey()
            key.protocols = version
            key.permissions = version.contains(2)
            let asker = FakeAsker(pins: ["1234"])
            let result = try USBKeyClient(link: key, asker: asker).run(request(.get))
            guard case .signed(let id, let authData, let signature, let user) = result else { return XCTFail("not signed") }
            XCTAssertEqual(id, key.held[0].id)
            XCTAssertEqual(user, Data("ada".utf8))
            XCTAssertEqual(authData.count, 37)
            XCTAssertEqual(signature, Data([0x30, 0x00]))
            XCTAssertEqual(asker.asked, [false])
            XCTAssertEqual(key.proved, 1, "the request carried the token's proof")
            XCTAssertEqual(key.tokenFor, key.permissions ? "login.example.com:2" : "any")
            XCTAssertEqual(asker.shown.last, .done)
            XCTAssertTrue(asker.shown.contains(.touch))
        }
    }

    func testAWrongPINIsAskedAgainAndNoIsNo() throws {
        let key = FakeKey()
        let asker = FakeAsker(pins: ["9999", "12", "1234"])
        _ = try USBKeyClient(link: key, asker: asker).run(request(.get))
        XCTAssertEqual(asker.asked, [false, true, true], "wrong, then too short, then right")
        XCTAssertEqual(key.retries, 7)

        let refused = FakeAsker(pins: [])
        XCTAssertThrowsError(try USBKeyClient(link: FakeKey(), asker: refused).run(request(.get))) {
            XCTAssertEqual($0 as? USBKeyError, .cancelled)
        }
        let locked = FakeKey()
        locked.retries = 0
        XCTAssertThrowsError(try USBKeyClient(link: locked, asker: answering(["1234"])).run(request(.get))) {
            XCTAssertEqual($0 as? USBKeyError, .status(USBKeyError.pinBlocked))
        }
    }

    func testNoPINIsAskedWhereNeitherTheSiteNorTheKeyWantsIt() throws {
        let key = FakeKey()
        let asker = FakeAsker(pins: [])
        _ = try USBKeyClient(link: key, asker: asker).run(request(.get, verification: "discouraged"))
        XCTAssertEqual(asker.asked, [])
        XCTAssertEqual(key.proved, 0)
        // A key that always verifies asks whatever the site said.
        let strict = FakeKey()
        strict.options["alwaysUv"] = true
        let asked = FakeAsker(pins: ["1234"])
        _ = try USBKeyClient(link: strict, asker: asked).run(request(.get, verification: "discouraged"))
        XCTAssertEqual(asked.asked, [false])
        // A key with no PIN can't verify you: said plainly, not tried.
        let bare = FakeKey()
        bare.options["clientPin"] = false
        XCTAssertThrowsError(try USBKeyClient(link: bare, asker: answering([])).run(request(.get))) {
            guard case .unable = $0 as? USBKeyError else { return XCTFail("\($0)") }
        }
    }

    func testOfSeveralAccountsOnTheKeyYouPick() throws {
        let key = FakeKey()
        key.held.append((Data(repeating: 0xB2, count: 64), Data("bob".utf8), "bob@example.com"))
        let asker = FakeAsker(pins: ["1234"])
        asker.picks = 1
        guard case .signed(let id, _, _, let user) = try USBKeyClient(link: key, asker: asker).run(request(.get)) else { return XCTFail() }
        XCTAssertEqual(asker.offered, ["ada@example.com", "bob@example.com"])
        XCTAssertEqual(id, key.held[1].id)
        XCTAssertEqual(user, Data("bob".utf8))
    }

    func testALongListOfCredentialsIsAskedInPiecesWithoutATouch() throws {
        XCTAssertEqual(USBKeyClient.pieces((0..<20).map { Data(repeating: UInt8($0), count: 64) }, limit: 8, room: 880).map(\.count), [8, 8, 4])
        XCTAssertEqual(USBKeyClient.pieces([Data(count: 600), Data(count: 600), Data(count: 10)], limit: nil, room: 700).map(\.count), [1, 2])
        XCTAssertEqual(USBKeyClient.pieces([], limit: 8, room: 700).count, 0)
        let key = FakeKey()
        var wanted = request(.get)
        wanted.allow = (0..<19).map { Data(repeating: UInt8($0), count: 64) } + [key.held[0].id]
        guard case .signed(let id, _, _, _) = try USBKeyClient(link: key, asker: answering(["1234"])).run(wanted) else { return XCTFail() }
        XCTAssertEqual(id, key.held[0].id)
        XCTAssertEqual(key.quiet, 3, "three pieces asked without a touch")
        XCTAssertEqual(key.touched.map(\.count), [1], "then the one it holds, with one")
        // None of them on this key.
        wanted.allow = (0..<19).map { Data(repeating: UInt8($0), count: 64) }
        XCTAssertThrowsError(try USBKeyClient(link: FakeKey(), asker: answering(["1234"])).run(wanted)) {
            XCTAssertEqual($0 as? USBKeyError, .status(USBKeyError.noCredentials))
            XCTAssertEqual(USBKeyClient.words(for: $0).name, "NotAllowedError")
        }
    }

    func testANewCredentialComesBackInTheSitesShape() throws {
        let key = FakeKey()
        var wanted = request(.create)
        wanted.residentKey = "required"
        guard case .made(let id, let object) = try USBKeyClient(link: key, asker: answering(["1234"])).run(wanted) else { return XCTFail() }
        XCTAssertEqual(id, Data(repeating: 0xD4, count: 32))
        let read = try XCTUnwrap(KeyCBOR.decode(object))
        XCTAssertEqual(read["fmt"]?.string, "none", "the site asked for no attestation")
        XCTAssertEqual(read["attStmt"]?.pairs?.count, 0)
        XCTAssertEqual(USBKeyClient.credentialID(inAuthenticatorData: try XCTUnwrap(read["authData"]?.data)), id)
        XCTAssertEqual(key.stored, true)
        XCTAssertEqual(key.tokenFor, "login.example.com:3")
        XCTAssertEqual(key.made?[2]?["id"]?.string, "login.example.com")
        XCTAssertEqual(key.made?[3]?["name"]?.string, "ada@example.com")

        wanted.attestation = "direct"
        guard case .made(_, let direct) = try USBKeyClient(link: FakeKey(), asker: answering(["1234"])).run(wanted) else { return XCTFail() }
        XCTAssertEqual(KeyCBOR.decode(direct)?["fmt"]?.string, "packed")
        XCTAssertEqual(KeyCBOR.decode(direct)?["attStmt"]?["alg"]?.int, -7)

        // One the key already holds for the account.
        wanted.exclude = [key.held[0].id]
        XCTAssertThrowsError(try USBKeyClient(link: FakeKey(), asker: answering(["1234"])).run(wanted)) {
            XCTAssertEqual($0 as? USBKeyError, .status(USBKeyError.credentialExcluded))
            XCTAssertEqual(USBKeyClient.words(for: $0).name, "InvalidStateError")
        }
    }

    // MARK: - what the page's request becomes

    @MainActor func testTheClientDataIsWrittenAsTheStandardHasIt() {
        let challenge = Data([0xFB, 0xFF, 0x01])
        let own = Passkeys.clientDataJSON(kind: "get", challenge: challenge, origin: "https://login.example.com", top: "")
        XCTAssertEqual(String(decoding: own, as: UTF8.self),
                       #"{"type":"webauthn.get","challenge":"-_8B","origin":"https://login.example.com","crossOrigin":false}"#)
        let framed = Passkeys.clientDataJSON(kind: "create", challenge: challenge, origin: "https://a.example.com", top: "https://example.com")
        XCTAssertEqual(String(decoding: framed, as: UTF8.self),
                       #"{"type":"webauthn.create","challenge":"-_8B","origin":"https://a.example.com","crossOrigin":true,"topOrigin":"https://example.com"}"#)
        let odd = Passkeys.clientDataJSON(kind: "get", challenge: challenge, origin: "https://a\"b\\c\n", top: "")
        XCTAssertNotNil(try? JSONSerialization.jsonObject(with: odd))
    }

    @MainActor func testAPagesRequestBecomesTheKeys() throws {
        let id = Passkeys.text(Data([9, 9, 9]))
        let get: [String: Any] = ["kind": "get", "userVerification": "required",
                                  "allowCredentials": [["id": id, "transports": ["usb"]]]]
        let asked = try XCTUnwrap(Passkeys.keyRequest(get, rp: "example.com", origin: "https://example.com", top: "", challenge: Data([1])))
        XCTAssertEqual(asked.key.allow, [Data([9, 9, 9])])
        XCTAssertEqual(asked.key.verification, "required")
        XCTAssertEqual(asked.key.clientDataHash, Data(SHA256.hash(data: asked.clientData)))
        let create: [String: Any] = ["kind": "create", "user": ["id": Passkeys.text(Data([7])), "name": "ada", "displayName": ""],
                                     "algorithms": [-8, -7], "residentKey": "required", "attestation": "direct",
                                     "excludeCredentials": [["id": id, "transports": []]]]
        let made = try XCTUnwrap(Passkeys.keyRequest(create, rp: "example.com", origin: "https://example.com", top: "", challenge: Data([1])))
        XCTAssertEqual(made.key.userID, Data([7]))
        XCTAssertEqual(made.key.userDisplay, "ada")
        XCTAssertEqual(made.key.algorithms, [-8, -7])
        XCTAssertEqual(made.key.residentKey, "required")
        XCTAssertEqual(made.key.attestation, "direct")
        XCTAssertEqual(made.key.exclude, [Data([9, 9, 9])])
        XCTAssertNil(Passkeys.keyRequest(["kind": "create"], rp: "example.com", origin: "https://example.com", top: "", challenge: Data([1])))
    }

    @MainActor func testWhatGoesToTheKeyInABuildOfYourOwn() {
        XCTAssertTrue(Passkeys.forKeyAlone(["kind": "get"]), "a sign-in naming no key, as Microsoft's")
        XCTAssertFalse(Passkeys.forKeyAlone(["kind": "get", "conditional": true]))
        XCTAssertTrue(Passkeys.forKeyAlone(["kind": "create"]))
        XCTAssertTrue(Passkeys.forKeyAlone(["kind": "create", "authenticatorAttachment": "cross-platform"]))
        XCTAssertFalse(Passkeys.forKeyAlone(["kind": "create", "authenticatorAttachment": "platform"]))
        XCTAssertFalse(Passkeys.forKeyAlone(["kind": "cancel"]))
        XCTAssertTrue(FormRelay.withoutPasskeysButKeys.contains("var anyKey = true;"))
        XCTAssertTrue(FormRelay.withoutPasskeys.contains("var anyKey = false;"))
    }

    // MARK: - a key that is really there

    /// `RELAY_USBKEY=1 swift test --filter USBKeyTests/testAKeyPluggedInSaysWhatItIs`
    /// with a key in: asks it what it is, which needs no touch and no PIN.
    func testAKeyPluggedInSaysWhatItIs() throws {
        guard ProcessInfo.processInfo.environment["RELAY_USBKEY"] == "1" else { throw XCTSkip("needs a key, and RELAY_USBKEY=1") }
        let device = try XCTUnwrap(HIDKeyLink.devices().first, "no key plugged in")
        let link = try HIDKeyLink(device)
        defer { link.close() }
        let info = try USBKeyClient(link: link, asker: nil).info()
        print("USBKEY name=\(HIDKeyLink.name(of: device)) versions=\(info.versions) options=\(info.options.sorted { $0.key < $1.key }) protocols=\(info.protocols) max=\(info.maxMessage) listed=\(String(describing: info.maxListed))")
        XCTAssertTrue(info.versions.contains { $0.hasPrefix("FIDO_2") })
        // Neither of these spends a try at the PIN.
        guard info.hasPIN, let version = info.protocols.first(where: { $0 == 1 || $0 == 2 }) else { return }
        let left = try link.send(0x06, .map([(.int(1), .int(version)), (.int(2), .int(1))]), waiting: { _ in })?[3]?.int
        let peer = try XCTUnwrap(try link.send(0x06, .map([(.int(1), .int(version)), (.int(2), .int(2))]), waiting: { _ in })?[1])
        let shared = try XCTUnwrap(KeyPINProtocol(version: version, peer: peer), "the key's half of the agreement")
        XCTAssertEqual(shared.encrypt(KeyPINProtocol.hash(pin: "0000"))?.count, version == 1 ? 16 : 32)
        print("USBKEY protocol=\(version) retries=\(String(describing: left)) agreed=true")
    }
}

/// What you would answer.
private final class FakeAsker: USBKeyAsker {
    var pins: [String]
    var picks: Int?
    var asked: [Bool] = []
    var offered: [String] = []
    var shown: [USBKeyState] = []
    init(pins: [String]) { self.pins = pins }
    func show(_ state: USBKeyState) { shown.append(state) }
    func pin(wrong: Bool, left: Int?) -> String? {
        asked.append(wrong)
        return pins.isEmpty ? nil : pins.removeFirst()
    }
    func pick(_ accounts: [String]) -> Int? {
        offered = accounts
        return picks
    }
}

/// A key as the standard describes one, with the PIN 1234 and one account.
private final class FakeKey: USBKeyLink {
    var protocols = [2, 1]
    var permissions = true
    var options: [String: Bool] = ["clientPin": true, "rk": true, "up": true]
    var retries = 8
    var held: [(id: Data, user: Data, name: String)] = [(Data(repeating: 0xA1, count: 64), Data("ada".utf8), "ada@example.com")]
    private let own = P256.KeyAgreement.PrivateKey()
    private let token = Data((0..<32).map { UInt8($0) })
    private var version = 1
    private var rest: [KeyCBOR] = []
    /// Requests that carried the token's proof, and what the token was for.
    var proved = 0
    var tokenFor = ""
    /// Asked without a touch, and the lists asked with one.
    var quiet = 0
    var touched: [[Data]] = []
    var stored: Bool?
    var made: KeyCBOR?

    func cancel() {}

    private func cose() -> KeyCBOR {
        let raw = own.publicKey.x963Representation
        return .map([(.int(1), .int(2)), (.int(3), .int(-25)), (.int(-1), .int(1)),
                     (.int(-2), .bytes(raw.subdata(in: 1..<33))), (.int(-3), .bytes(raw.subdata(in: 33..<65)))])
    }

    private func check(_ proof: KeyCBOR?, _ protocolNumber: KeyCBOR?, over hash: Data) throws {
        guard let proof = proof?.data else {
            if options["alwaysUv"] == true { throw USBKeyError.status(0x36) }
            return
        }
        guard protocolNumber?.int == version, proof == KeyPINProtocol.sign(version: version, token: token, hash) else {
            throw USBKeyError.status(USBKeyError.pinAuthInvalid)
        }
        proved += 1
    }

    private func answer(_ account: (id: Data, user: Data, name: String), count: Int?) -> KeyCBOR {
        var pairs: [(KeyCBOR, KeyCBOR)] = [
            (.int(1), .map([(.text("id"), .bytes(account.id)), (.text("type"), .text("public-key"))])),
            (.int(2), .bytes(Data(count: 32) + Data([0x05]) + Data(count: 4))), (.int(3), .bytes(Data([0x30, 0x00]))),
            (.int(4), .map([(.text("id"), .bytes(account.user)), (.text("name"), .text(account.name))])),
        ]
        if let count { pairs.append((.int(5), .int(count))) }
        return .map(pairs)
    }

    func send(_ command: UInt8, _ body: KeyCBOR?, waiting: (Bool) -> Void) throws -> KeyCBOR? {
        // Through the wire and back, as a real one's would be.
        let body = body.flatMap { KeyCBOR.decode($0.encoded) }
        switch command {
        case 0x04:
            var all = options
            if permissions { all["pinUvAuthToken"] = true }
            return .map([
                (.int(1), .array([.text("FIDO_2_0"), .text("FIDO_2_1")])),
                (.int(4), .map(all.map { (.text($0.key), .bool($0.value)) })),
                (.int(5), .int(1200)), (.int(6), .array(protocols.map { .int($0) })), (.int(7), .int(8)),
            ])
        case 0x06:
            let asked = body?[1]?.int ?? 0
            switch body?[2]?.int {
            case 1: return .map([(.int(3), .int(retries))])
            case 2: return .map([(.int(1), cose())])
            case 5, 9:
                guard let peer = body?[3], let shared = KeyPINProtocol(version: asked, peer: peer, own: own),
                      let sealed = body?[6]?.data, let hash = shared.decrypt(sealed)
                else { throw USBKeyError.status(0x14) }
                guard hash == KeyPINProtocol.hash(pin: "1234") else {
                    retries -= 1
                    throw USBKeyError.status(USBKeyError.pinInvalid)
                }
                version = asked
                tokenFor = body?[2]?.int == 9 ? "\(body?[10]?.string ?? ""):\(body?[9]?.int ?? 0)" : "any"
                return .map([(.int(2), .bytes(shared.encrypt(token)!))])
            default: throw USBKeyError.status(0x3E)
            }
        case 0x02:
            let hash = body?[2]?.data ?? Data()
            try check(body?[6], body?[7], over: hash)
            let listed = body?[3]?.list?.compactMap { $0["id"]?.data } ?? []
            let silent = body?[5]?["up"]?.flag == false
            if silent { quiet += 1 } else { touched.append(listed); waiting(true) }
            let found = listed.isEmpty ? held : held.filter { listed.contains($0.id) }
            guard let first = found.first else { throw USBKeyError.status(USBKeyError.noCredentials) }
            rest = found.dropFirst().map { answer($0, count: nil) }
            return answer(first, count: listed.isEmpty && found.count > 1 ? found.count : nil)
        case 0x08:
            guard !rest.isEmpty else { throw USBKeyError.status(0x30) }
            return rest.removeFirst()
        case 0x01:
            let hash = body?[1]?.data ?? Data()
            try check(body?[8], body?[9], over: hash)
            waiting(true)
            let excluded = body?[5]?.list?.compactMap { $0["id"]?.data } ?? []
            if held.contains(where: { excluded.contains($0.id) }) { throw USBKeyError.status(USBKeyError.credentialExcluded) }
            stored = body?[7]?["rk"]?.flag
            made = body
            let id = Data(repeating: 0xD4, count: 32)
            let authData = Data(count: 32) + Data([0x45]) + Data(count: 4) + Data(count: 16) + Data([0, UInt8(id.count)]) + id + Data([0xA0])
            return .map([(.int(1), .text("packed")), (.int(2), .bytes(authData)),
                         (.int(3), .map([(.text("alg"), .int(-7)), (.text("sig"), .bytes(Data([1])))]))])
        default:
            throw USBKeyError.status(0x01)
        }
    }
}
