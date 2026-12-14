import WebKit
import XCTest
@testable import Relay

/// A JSON page laid out as a tree, with the text as it came a click away
/// (JSONView.swift). Run in a real web view on a document WebKit made from
/// JSON itself, as a page from the web is.
@MainActor
final class JSONViewTests: XCTestCase {
    private final class Loaded: NSObject, WKNavigationDelegate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var done = false
        func wait() async {
            if done { return }
            await withCheckedContinuation { continuation = $0 }
        }
        private func finish() {
            done = true
            continuation?.resume()
            continuation = nil
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }
    }

    /// A web view with the script armed, showing TEXT sent as TYPE.
    private func page(_ text: String, type: String = "application/json", raw: Bool = false,
                      at address: String = "https://example.com/data.json") async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(WKUserScript(
            source: raw ? JSONView.opensRaw : JSONView.opensFormatted,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Web.world))
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let loaded = Loaded()
        view.navigationDelegate = loaded
        view.load(Data(text.utf8), mimeType: type, characterEncodingName: "utf-8", baseURL: URL(string: address)!)
        await loaded.wait()
        return view
    }

    private func ask(_ view: WKWebView, _ js: String) async -> Any? {
        await withCheckedContinuation { answer in
            view.evaluateJavaScript(js, in: nil, in: Web.world) { answer.resume(returning: try? $0.get()) }
        }
    }

    private let sample = #"{"id": 12345678901234567890, "name": "Relay", "home": "https://example.com/a?b=1", "tags": ["a", "b"], "none": null, "on": true, "empty": {}, "name": "twice"}"#

    func testAJSONPageOpensAsATreeWithItsTextKept() async {
        let view = await page(sample)
        do { let got = await ask(view, JSONView.state) as? String; XCTAssertEqual(got, "formatted") }
        do { let got = await ask(view, "document.querySelector('pre').hidden") as? Bool; XCTAssertEqual(got, true) }
        do { let got = await ask(view, "document.querySelector('pre').textContent") as? String; XCTAssertEqual(got, sample) }
        let shown = await ask(view, "document.getElementById('relay-json').innerText") as? String ?? ""
        // A number as it was written, not as a double would round it.
        XCTAssertTrue(shown.contains("12345678901234567890"), shown)
        // A key sent twice is shown twice.
        XCTAssertEqual(shown.components(separatedBy: "\"name\"").count, 3, shown)
        XCTAssertTrue(shown.contains("\"empty\": {}"), shown)
        do { let got = await ask(view, "document.querySelector('#relay-json .s a').href") as? String; XCTAssertEqual(got, "https://example.com/a?b=1") }
        do { let got = await ask(view, "document.querySelectorAll('#relay-json .k').length") as? Int; XCTAssertEqual(got, 8) }
    }

    func testTheSwitchGoesToRawAndBack() async {
        let view = await page(sample)
        do { let got = await ask(view, JSONView.flip) as? Bool; XCTAssertEqual(got, true) }
        do { let got = await ask(view, JSONView.state) as? String; XCTAssertEqual(got, "raw") }
        do { let got = await ask(view, "document.querySelector('pre').hidden") as? Bool; XCTAssertEqual(got, false) }
        do { let got = await ask(view, "document.getElementById('relay-json').hidden") as? Bool; XCTAssertEqual(got, true) }
        _ = await ask(view, "document.querySelector('#relay-json-bar .set:last-child button').click()")
        do { let got = await ask(view, JSONView.state) as? String; XCTAssertEqual(got, "formatted") }
    }

    func testOffInSettingsAPageOpensAsItsTextWithTheSwitchThere() async {
        let view = await page(sample, raw: true)
        do { let got = await ask(view, JSONView.state) as? String; XCTAssertEqual(got, "raw") }
        do { let got = await ask(view, "document.querySelector('pre').hidden") as? Bool; XCTAssertEqual(got, false) }
        // The tree isn't made until it is asked for.
        do { let got = await ask(view, "document.getElementById('relay-json') === null") as? Bool; XCTAssertEqual(got, true) }
        do { let got = await ask(view, JSONView.flip) as? Bool; XCTAssertEqual(got, true) }
        do { let got = await ask(view, "document.querySelectorAll('#relay-json .k').length") as? Int; XCTAssertEqual(got, 8) }
    }

    func testFoldingAndALongListInSteps() async {
        let long = "{\"rows\": [" + (0..<1200).map(String.init).joined(separator: ",") + "], \"deep\": {\"a\": {\"b\": 1}}}"
        let view = await page(long)
        do { let got = await ask(view, "document.querySelectorAll('#relay-json .nu').length") as? Int; XCTAssertEqual(got, 501) }
        do { let got = await ask(view, "document.querySelector('#relay-json .more').textContent") as? String; XCTAssertEqual(got, "Show more (700 left)") }
        _ = await ask(view, "document.querySelector('#relay-json .more').click()")
        _ = await ask(view, "document.querySelector('#relay-json .more').click()")
        do { let got = await ask(view, "document.querySelectorAll('#relay-json .nu').length") as? Int; XCTAssertEqual(got, 1201) }
        do { let got = await ask(view, "document.querySelector('#relay-json .more') === null") as? Bool; XCTAssertEqual(got, true) }
        // Collapse All leaves the top open and shuts what is under it.
        _ = await ask(view, "document.querySelectorAll('#relay-json-bar .fold button')[1].click()")
        do { let got = await ask(view, "document.querySelectorAll('#relay-json .fold:not(.shut)').length") as? Int; XCTAssertEqual(got, 1) }
        _ = await ask(view, "document.querySelector('#relay-json .fold.shut > .h > .t').click()")
        do { let got = await ask(view, "document.querySelectorAll('#relay-json .fold:not(.shut)').length") as? Int; XCTAssertEqual(got, 2) }
    }

    func testWhatIsNotJSONIsLeftAlone() async {
        for (text, type, address) in [
            ("{\"a\": 1", "application/json", "https://example.com/broken.json"),
            ("{\"a\": 1}", "text/plain", "https://example.com/notes.txt"),
            ("\"just a string\"", "application/json", "https://example.com/s.json"),
            ("<html><body><pre>{\"a\": 1}</pre></body></html>", "text/html", "https://example.com/page.json"),
        ] {
            let view = await page(text, type: type, at: address)
            do { let got = await ask(view, JSONView.state) as? String; XCTAssertNil(got, address) }
            do { let got = await ask(view, "document.getElementById('relay-json-bar') === null") as? Bool; XCTAssertEqual(got, true, address) }
        }
    }

    func testOtherJSONTypesAndPlainTextNamedJSON() async {
        for (type, address) in [
            ("application/schema+json", "https://example.com/schema"),
            ("text/plain", "https://example.com/data.json"),
        ] {
            let view = await page("[1, 2]", type: type, at: address)
            do { let got = await ask(view, JSONView.state) as? String; XCTAssertEqual(got, "formatted", type) }
        }
    }

    func testTheCommandAndTheSettingAreOffered() {
        XCTAssertNotNil(Command.named("view.json"))
        XCTAssertNotNil(SettingsIndex.item("pages.json"))
        XCTAssertTrue(SettingsIndex.find("json").contains { $0.id == "pages.json" })
    }
}
