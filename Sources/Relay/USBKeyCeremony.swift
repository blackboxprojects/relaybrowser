import AppKit
import CryptoKit
import IOKit.hid

// Fork: one request for a security key, from the page's asking to the
// key's answer: the key found (or waited for), spoken to on a thread of its
// own (see USBKey.swift), and what you are shown meanwhile, as sheets on the
// window that asked.
final class USBKeyCeremony: USBKeyAsker {
    private let request: USBKeyRequest
    private let site: String
    private weak var window: NSWindow?
    private let done: (Result<USBKeyResult, Error>) -> Void

    private let lock = NSLock()
    private var called = false
    private var client: USBKeyClient?
    /// The last thing shown, as the key's thread knows it.
    private var said: Shown?

    private enum Shown: Equatable { case nothing, plug, touch }

    /// `done` is called once, on the main thread.
    init(_ request: USBKeyRequest, site: String, window: NSWindow?, done: @escaping (Result<USBKeyResult, Error>) -> Void) {
        self.request = request
        self.site = site
        self.window = window
        self.done = done
    }

    func start() {
        let thread = Thread { [self] in
            let result = Result { try self.work() }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.dismiss()
                    if case .failure(let error) = result, let words = USBKeyClient.words(for: error).shown, !self.isCalledOff {
                        self.tell(words)
                    }
                }
                self.done(result)
            }
        }
        thread.name = "relay.usbkey"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// From the main thread: the page let go, or another request came.
    func cancel() {
        lock.lock()
        called = true
        let client = self.client
        lock.unlock()
        client?.cancel()
    }

    private var isCalledOff: Bool {
        lock.lock()
        defer { lock.unlock() }
        return called
    }

    private func work() throws -> USBKeyResult {
        // No key in: asked for, and waited on for a minute.
        var devices = HIDKeyLink.devices()
        if devices.isEmpty {
            put(.plug)
            let until = Date().addingTimeInterval(60)
            while devices.isEmpty {
                guard !isCalledOff else { throw USBKeyError.cancelled }
                guard Date() < until else { throw USBKeyError.noKey }
                Thread.sleep(forTimeInterval: 0.4)
                devices = HIDKeyLink.devices()
            }
            // A key just pushed in needs a moment before it answers.
            Thread.sleep(forTimeInterval: 0.3)
        }
        guard !isCalledOff else { throw USBKeyError.cancelled }
        let link = try HIDKeyLink(devices[0])
        defer { link.close() }
        let client = USBKeyClient(link: link, asker: self)
        lock.lock()
        self.client = client
        let already = called
        lock.unlock()
        if already { throw USBKeyError.cancelled }
        return try client.run(request)
    }

    // MARK: - USBKeyAsker, from the key's thread

    func show(_ state: USBKeyState) { put(state == .touch ? .touch : .nothing) }

    private func put(_ shown: Shown) {
        guard shown != said else { return }
        said = shown
        DispatchQueue.main.async { MainActor.assumeIsolated { self.present(shown) } }
    }

    func pin(wrong: Bool, left: Int?) -> String? {
        said = .nothing
        var answer: String?
        let waiting = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.dismiss()
                let alert = NSAlert()
                alert.messageText = wrong ? "That PIN wasn't right" : "Enter your security key's PIN"
                var text = "To sign in to \(self.site). The PIN goes to the key, never to the site."
                if let left { text += left == 1 ? "\n\nOne try left before the key locks." : "\n\n\(left) tries left before the key locks." }
                alert.informativeText = text
                alert.icon = NSImage(systemSymbolName: "key.horizontal.fill", accessibilityDescription: nil)
                let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
                field.placeholderString = "PIN"
                alert.accessoryView = field
                alert.addButton(withTitle: "Continue")
                alert.addButton(withTitle: "Cancel")
                alert.window.initialFirstResponder = field
                self.run(alert) { response in
                    if response == .alertFirstButtonReturn { answer = field.stringValue }
                    waiting.signal()
                }
            }
        }
        waiting.wait()
        return answer
    }

    func pick(_ accounts: [String]) -> Int? {
        said = .nothing
        var answer: Int?
        let waiting = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.dismiss()
                let alert = NSAlert()
                alert.messageText = "Which account?"
                alert.informativeText = "This key holds more than one for \(self.site)."
                alert.icon = NSImage(systemSymbolName: "key.horizontal.fill", accessibilityDescription: nil)
                let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
                // By place, not by name: two accounts may be called the same.
                for name in accounts {
                    menu.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: ""))
                }
                alert.accessoryView = menu
                alert.addButton(withTitle: "Sign In")
                alert.addButton(withTitle: "Cancel")
                self.run(alert) { response in
                    if response == .alertFirstButtonReturn { answer = menu.indexOfSelectedItem }
                    waiting.signal()
                }
            }
        }
        waiting.wait()
        return answer
    }

    // MARK: - on the window

    @MainActor private var status: NSAlert?

    /// What is on the window while the key is waited on. Cancel on it
    /// calls the whole thing off.
    @MainActor private func present(_ shown: Shown) {
        dismiss()
        guard shown != .nothing, !isCalledOff, let window = window ?? NSApp.keyWindow else { return }
        let alert = NSAlert()
        alert.messageText = shown == .touch ? "Touch your security key" : "Plug in your security key"
        alert.informativeText = shown == .touch ? "To sign in to \(site)." : "To sign in to \(site), with a key on USB."
        alert.icon = NSImage(systemSymbolName: "key.horizontal.fill", accessibilityDescription: nil)
        alert.addButton(withTitle: "Cancel")
        status = alert
        alert.beginSheetModal(for: window) { [weak self, weak alert] response in
            // Taken down by Relay: not your no.
            guard let self, response != .abort else { return }
            if self.status === alert { self.status = nil }
            self.cancel()
        }
    }

    @MainActor private func dismiss() {
        guard let alert = status else { return }
        status = nil
        if let parent = alert.window.sheetParent { parent.endSheet(alert.window, returnCode: .abort) } else { alert.window.close() }
    }

    @MainActor private func run(_ alert: NSAlert, then: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = window ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: then)
        } else {
            then(alert.runModal())
        }
    }

    @MainActor private func tell(_ words: String) {
        let alert = NSAlert()
        alert.messageText = "The security key couldn't be used"
        alert.informativeText = words
        alert.icon = NSImage(systemSymbolName: "key.horizontal.fill", accessibilityDescription: nil)
        alert.addButton(withTitle: "OK")
        run(alert) { _ in }
    }
}
