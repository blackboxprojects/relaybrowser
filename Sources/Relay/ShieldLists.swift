import Combine
import CryptoKit
import SwiftUI
import WebKit

/// Fork: the lists the blocker takes from the people who keep them (EasyList
/// for advertising, EasyPrivacy for tracking), beside Shield's own few rules.
///
/// They are fetched from their keepers, turned into WebKit's rules
/// (FilterRules) and compiled by WebKit once; WebKit keeps the compiled form
/// on disk, so a launch only looks it up. Nothing here runs in a page: the
/// rules are enforced inside WebKit's networking, in private tabs and
/// containers as anywhere, and no extension is asked.
@MainActor
final class ShieldLists: ObservableObject {
    static let shared = ShieldLists()

    struct Source: Identifiable, Equatable {
        let id: String
        let title: String
        let about: String
        /// Where it is kept. One in several files is read as one list; a
        /// file not there (next year's, before it is begun) is passed over.
        let urls: [URL]
    }

    private static func ublock(_ names: [String]) -> [URL] {
        names.map { URL(string: "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/\($0).txt")! }
    }
    /// uBlock's own list is kept a file to a year since 2020.
    nonisolated static func years(now: Date = Date()) -> [String] {
        let year = Calendar(identifier: .gregorian).component(.year, from: now)
        return (2020...max(2020, year)).map { "filters-\($0)" }
    }

    /// What uBlock Origin Lite takes when first installed, so that Relay by
    /// itself stops what that does.
    static let sources = [
        Source(id: "easylist", title: "EasyList", about: "Advertising",
               urls: [URL(string: "https://easylist.to/easylist/easylist.txt")!]),
        Source(id: "easyprivacy", title: "EasyPrivacy", about: "Tracking",
               urls: [URL(string: "https://easylist.to/easylist/easyprivacy.txt")!]),
        Source(id: "ublock", title: "uBlock filters", about: "Advertising and pop-ups the two above miss",
               urls: ublock(["filters"] + years() + ["privacy", "quick-fixes", "unbreak"])),
        Source(id: "badware", title: "uBlock badware", about: "Sites that mislead or do harm",
               urls: ublock(["badware"])),
        Source(id: "pgl", title: "Peter Lowe's list", about: "Advertising and tracking servers",
               urls: [URL(string: "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=1&mimetype=plaintext")!]),
    ]

    static let onKey = "fork.shieldLists"
    /// On unless switched off (Settings › Custom › Blocking lists).
    static var on: Bool {
        get { Store.settings.object(forKey: onKey) as? Bool ?? true }
        set { Store.settings.set(newValue, forKey: onKey) }
    }

    static let levelKey = "fork.shieldLists.level"
    /// Complete unless chosen otherwise: what the lists did before there was
    /// a choice.
    static var level: FilterRules.Level {
        get { Store.settings.string(forKey: levelKey).flatMap(FilterRules.Level.init) ?? .complete }
        set { Store.settings.set(newValue.rawValue, forKey: levelKey) }
    }
    /// A level chosen while the lists were being fetched: fetched again after.
    private var again = false

    /// The level in Settings: every list is made again at it.
    func set(level: FilterRules.Level) {
        guard level != Self.level else { return }
        Self.level = level
        guard !Store.testing else { return }
        if busy { again = true } else { update(all: true) }
    }

    /// Fork: with uBlock Origin Lite installed and on, the lists stand down.
    /// It takes the same lists, and both at once asked every request twice
    /// for nothing more blocked. Back on by themselves when it is switched
    /// off or removed.
    @Published private(set) var yielding = false
    nonisolated static func yields(to installed: [(id: String, enabled: Bool)]) -> Bool {
        installed.contains { $0.id == Shipped.ublockLite && $0.enabled }
    }
    /// Switched on, and nothing they stand down for.
    var active: Bool { Self.on && !yielding }
    private var watching: AnyCancellable?

    /// A list is asked for again this long after it was last fetched: its
    /// keepers say four days.
    nonisolated static let fresh: TimeInterval = 4 * 24 * 3600
    nonisolated static func due(fetched: Date?, version: Int? = FilterRules.version, now: Date = Date()) -> Bool {
        guard let fetched, version == FilterRules.version else { return true }
        return now.timeIntervalSince(fetched) >= fresh || fetched > now
    }

    /// What is kept about a list between launches.
    struct Kept: Codable, Equatable {
        var fetched: Date
        /// WebKit's name for the compiled rules.
        var identifier: String
        var rules: Int
        var skipped: Int
        /// The FilterRules that made them; nil for the first.
        var version: Int?
    }

    nonisolated static func identifier(_ id: String, rules data: Data) -> String {
        prefix(id) + SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    nonisolated static func prefix(_ id: String) -> String { "relay-list-\(id)-" }

    @Published private(set) var kept: [String: Kept] = [:]
    /// What is going on, or went wrong, by list; for Settings.
    @Published private(set) var saying: [String: String] = [:]
    @Published private(set) var busy = false

    private let folder: URL
    private let store: WKContentRuleListStore?
    private var started = false

    init(folder: URL = Store.file("Shield"), store: WKContentRuleListStore? = WKContentRuleListStore.default()) {
        self.folder = folder
        self.store = store
        if let data = try? Data(contentsOf: folder.appendingPathComponent("lists.json")),
           let read = try? JSONDecoder().decode([String: Kept].self, from: data) {
            kept = read
        }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(kept) {
            try? data.write(to: folder.appendingPathComponent("lists.json"), options: .atomic)
        }
    }

    /// At launch, after Shield's own list: what was compiled before is
    /// looked up and put on, and a list never fetched or gone stale is
    /// fetched a little later, when the window is up and its page loading.
    func start() {
        watch()
        guard active, !started, let store else { return }
        started = true
        for source in Self.sources {
            guard let known = kept[source.id] else { continue }
            PopupBlock.shared.set(popups(of: source.id), as: source.id)
            store.lookUpContentRuleList(forIdentifier: known.identifier) { found, _ in
                MainActor.assumeIsolated {
                    if let found, self.active { Shield.shared.install(found, as: source.id) }
                    // Gone from WebKit's store: fetched and compiled again.
                    else if found == nil { self.kept[source.id] = nil }
                }
            }
        }
        guard !Store.testing else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    /// The extensions installed, watched for uBlock Origin Lite coming,
    /// going, or being switched on or off.
    private func watch() {
        guard watching == nil, !Store.testing, #available(macOS 15.4, *) else { return }
        watching = Extensions.shared.$installed.sink { [weak self] installed in
            let yields = Self.yields(to: installed.map { ($0.id, $0.enabled) })
            // After this turn: the list is published before it is set.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.yield(yields) } }
        }
    }

    func yield(_ yields: Bool) {
        guard yields != yielding else { return }
        yielding = yields
        if yields { takeOff() } else if Self.on { putOn() }
    }

    private func takeOff() {
        for source in Self.sources {
            Shield.shared.install(nil, as: source.id)
            PopupBlock.shared.set(nil, as: source.id)
        }
    }

    private func putOn() {
        started = false
        start()
        if !Store.testing { update() }
    }

    private func popupsFile(_ id: String) -> URL { folder.appendingPathComponent("popups-\(id).json") }
    private func popups(of id: String) -> PopupRules? {
        (try? Data(contentsOf: popupsFile(id))).flatMap { try? JSONDecoder().decode(PopupRules.self, from: $0) }
    }

    /// Fetches what is due, or with `all` every list, one after another.
    func update(all: Bool = false) {
        guard active, !busy else { return }
        let wanted = Self.sources.filter { all || Self.due(fetched: kept[$0.id]?.fetched, version: kept[$0.id]?.version) }
        guard !wanted.isEmpty else { return }
        busy = true
        Task {
            for source in wanted { await fetch(source) }
            busy = false
            if again {
                again = false
                update(all: true)
            }
        }
    }

    private func fetch(_ source: Source) async {
        saying[source.id] = "Fetching…"
        var text = ""
        for (index, url) in source.urls.enumerated() {
            var request = URLRequest(url: url)
            request.timeoutInterval = 60
            guard let (data, response) = try? await ProxyNetwork.session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let part = String(data: data, encoding: .utf8), Self.looksLikeAList(part)
            else {
                // The first is the list; a later file may not be there yet.
                if index == 0 {
                    saying[source.id] = "Couldn't be fetched"
                    return
                }
                continue
            }
            text += part + "\n"
        }
        saying[source.id] = "Preparing…"
        let level = Self.level
        let made = await Task.detached(priority: .utility) { () -> (json: String, identifier: String, rules: Int, skipped: Int, popups: PopupRules)? in
            let converted = FilterRules.convert(text, level: level)
            guard let data = try? JSONSerialization.data(withJSONObject: converted.rules, options: [.sortedKeys]) else { return nil }
            return (String(decoding: data, as: UTF8.self), Self.identifier(source.id, rules: data), converted.count, converted.skipped,
                    PopupRules.parse(text))
        }.value
        guard let made, made.rules > 0, let store else {
            saying[source.id] = "Couldn't be read"
            return
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(made.popups) { try? data.write(to: popupsFile(source.id), options: .atomic) }
        if active { PopupBlock.shared.set(made.popups, as: source.id) }
        let was = kept[source.id]
        if was?.identifier == made.identifier {
            // The same rules as before: only the date moves.
            kept[source.id]?.fetched = Date()
            kept[source.id]?.version = FilterRules.version
            saying[source.id] = nil
            save()
            return
        }
        do {
            let compiled = try await store.compileContentRuleList(forIdentifier: made.identifier, encodedContentRuleList: made.json)
            kept[source.id] = Kept(fetched: Date(), identifier: made.identifier, rules: made.rules, skipped: made.skipped, version: FilterRules.version)
            saying[source.id] = nil
            save()
            if active { Shield.shared.install(compiled, as: source.id) }
            sweep(source.id, keeping: made.identifier)
        } catch {
            saying[source.id] = "WebKit refused it: \(error.localizedDescription)"
        }
    }

    /// A page saying the list is elsewhere is not the list.
    nonisolated static func looksLikeAList(_ text: String) -> Bool {
        let head = text.prefix(400)
        return head.contains("[Adblock") || head.contains("! Title:") || head.contains("! Description:")
    }

    /// The compiled rules of that list from before, out of WebKit's store.
    private func sweep(_ id: String, keeping identifier: String) {
        guard let store else { return }
        store.getAvailableContentRuleListIdentifiers { identifiers in
            for old in identifiers ?? [] where old != identifier && old.hasPrefix(Self.prefix(id)) {
                store.removeContentRuleList(forIdentifier: old) { _ in }
            }
        }
    }

    /// The switch in Settings: off, the lists come off every page at once
    /// and are kept for the next time; on, they go back or are fetched.
    func set(on: Bool) {
        Self.on = on
        if !on { takeOff() } else if !yielding { putOn() }
    }

    /// For Settings: how a list stands.
    func status(of source: Source) -> String {
        if let saying = saying[source.id] { return saying }
        if yielding { return "Standing down" }
        guard let known = kept[source.id] else { return "Not fetched yet" }
        let day = known.fetched.formatted(date: .abbreviated, time: .omitted)
        return "\(known.rules.formatted()) rules, fetched \(day)"
    }
}

/// Settings › Custom › Blocking lists.
struct ShieldListsSettings: View {
    @ObservedObject private var lists = ShieldLists.shared
    @State private var on = ShieldLists.on
    @State private var level = ShieldLists.level

    var body: some View {
        GroupBlock(title: "Blocking lists", icon: "shield.lefthalf.filled") {
            Card {
                SettingRow(icon: "list.bullet.rectangle", title: "Block with the lists uBlock Origin uses",
                           detail: lists.yielding
                               ? "Standing down while uBlock Origin Lite is installed and on: it uses the same lists, and both at once only ask twice. They come back when it is switched off or removed."
                               : "EasyList, EasyPrivacy, uBlock's own and Peter Lowe's, fetched from their keepers and enforced by WebKit itself, in private tabs and containers too. A window a page opens to an advertiser they name is shut. No extension is needed. Needs Block ads and trackers on in Settings › Privacy.") {
                    Switch(on: Binding(get: { on }, set: { on = $0; lists.set(on: $0) }))
                }
                if on {
                    Rule()
                    SettingRow(icon: "slider.horizontal.3", title: "How much they do",
                               detail: "Basic blocks requests and hides nothing. Optimal also hides what the lists hide on sites they name. Complete hides on every site. A window a page opens to an advertiser is stopped at all three.") {
                        Segmented(options: FilterRules.Level.allCases.map { ($0, $0.title) },
                                  selection: Binding(get: { level }, set: { level = $0; lists.set(level: $0) }))
                    }
                    ForEach(ShieldLists.sources) { source in
                        Rule()
                        SettingRow(icon: "doc.text", title: source.title, detail: "\(source.about). \(lists.status(of: source))") {
                            EmptyView()
                        }
                    }
                    Rule()
                    SettingRow(icon: "arrow.clockwise", title: "Update the lists",
                               detail: "They update on their own every four days.") {
                        Button(lists.busy ? "Updating…" : "Update Now") { lists.update(all: true) }
                            .disabled(lists.busy)
                    }
                }
            }
        }
    }
}
