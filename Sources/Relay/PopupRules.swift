import Foundation

/// Fork: the lists' pop-up filters (`$popup`), kept for Relay to ask itself.
///
/// WebKit's rule lists have a kind for a window a page opens, and FilterRules
/// hands the filters over as that. It is asked only of the address given to
/// window.open, though, and an advertising script seldom gives its own there:
/// it opens a blank window and sends it on, opens a page of the site's that
/// redirects, or clicks a link it has just made. The window then came up and
/// went to the advertiser unasked of anything. uBlock Origin Lite stops these
/// by looking at where a window a page opened has got to, and shutting it
/// when that is a place the lists name. So does Relay now (Browser's
/// createWebViewWith and decidePolicyFor): asked for outright, the window is
/// refused; sent there afterwards, it is shut. Either way the tab that asked
/// shows the sign for a pop-up blocked, where it can still be opened.
struct PopupRules: Codable, Equatable {
    struct Rule: Codable, Equatable {
        /// The address, as FilterRules.pattern writes one; nil for any.
        var expression: String?
        /// The sites whose pages it is said of, and those it is not; a name
        /// stands for its subdomains too. Empty: any site's.
        var from: [String] = []
        var notFrom: [String] = []
        /// Only a window to another site than the one that opened it.
        var third = false
    }

    /// Whole sites, by name: `||ads.example^$popup`.
    var hosts: [String] = []
    var rules: [Rule] = []
    /// The exceptions (`@@`), the same two ways.
    var allowHosts: [String] = []
    var allow: [Rule] = []

    var isEmpty: Bool { hosts.isEmpty && rules.isEmpty }

    /// Options beside `popup` that leave a filter one Relay can ask: the
    /// other kinds it may also name, and what changes nothing here.
    private static let beside: Set<String> = [
        "important", "all", "document", "doc", "script", "image", "stylesheet", "css", "font", "media",
        "xmlhttprequest", "xhr", "websocket", "ping", "beacon", "other", "subdocument", "frame", "object",
    ]

    static func parse(_ text: String) -> PopupRules {
        var out = PopupRules()
        var hosts = Set<String>()
        var allowHosts = Set<String>()
        text.enumerateLines { raw, _ in
            let line = raw.trimmingCharacters(in: .whitespaces)
            // Cheap first: most of a list is not about windows.
            guard line.contains("popup") || line.hasSuffix("$all") || line.contains("$all,"),
                  !line.hasPrefix("!"), !line.contains("##"), !line.contains("#@#") else { return }
            guard let read = read(line) else { return }
            if let host = read.host {
                if read.excepts { allowHosts.insert(host) } else { hosts.insert(host) }
            } else if read.excepts {
                out.allow.append(read.rule)
            } else {
                out.rules.append(read.rule)
            }
        }
        out.hosts = hosts.sorted()
        out.allowHosts = allowHosts.sorted()
        return out
    }

    /// One filter: a whole site by name, or a rule. Nil for a filter that is
    /// not about windows, or says more than is kept here.
    static func read(_ line: String) -> (excepts: Bool, host: String?, rule: Rule)? {
        var filter = line
        let excepts = filter.hasPrefix("@@")
        if excepts { filter.removeFirst(2) }
        guard let dollar = filter.lastIndex(of: "$") else { return nil }
        let options = filter[filter.index(after: dollar)...].split(separator: ",").map { $0.lowercased() }
        filter = String(filter[..<dollar])
        guard !(filter.count > 1 && filter.hasPrefix("/") && filter.hasSuffix("/")) else { return nil }

        var rule = Rule()
        var windows = false
        for option in options {
            if option.hasPrefix("domain=") || option.hasPrefix("from=") {
                for part in option.split(separator: "=", maxSplits: 1).last?.split(separator: "|") ?? [] {
                    var site = String(part)
                    let not = site.hasPrefix("~")
                    if not { site.removeFirst() }
                    // `example.*`, any ending: not a name to compare.
                    guard !site.isEmpty, site.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
                    if not { rule.notFrom.append(site) } else { rule.from.append(site) }
                }
                continue
            }
            switch option {
            case "popup", "all": windows = true
            case "third-party", "3p", "~first-party", "~1p": rule.third = true
            // A window to the site's own pages only: none of the lists' are.
            case "first-party", "1p", "~third-party", "~3p", "~popup": return nil
            default: guard beside.contains(option) else { return nil }
            }
        }
        guard windows else { return nil }

        let any = filter.allSatisfy { $0 == "*" }
        if any {
            // Every window: only ever said of sites by name.
            guard !rule.from.isEmpty else { return nil }
            return (excepts, nil, rule)
        }
        guard let pattern = FilterRules.pattern(for: filter) else { return nil }
        if let host = pattern.host, rule.from.isEmpty, rule.notFrom.isEmpty, !rule.third {
            return (excepts, host, rule)
        }
        rule.expression = pattern.expression
        return (excepts, nil, rule)
    }
}

/// The pop-up filters of every list that is on, ready to be asked.
@MainActor
final class PopupBlock {
    static let shared = PopupBlock()

    private struct Ready {
        var hosts: Set<String>
        var rules: [(rule: PopupRules.Rule, expression: NSRegularExpression?)]
        var allowHosts: Set<String>
        var allow: [(rule: PopupRules.Rule, expression: NSRegularExpression?)]
    }

    private var lists: [String: Ready] = [:]

    var isEmpty: Bool { lists.isEmpty }

    /// A list's filters put on, or (nil) taken off.
    func set(_ rules: PopupRules?, as name: String) {
        guard let rules, !rules.isEmpty else { lists[name] = nil; return }
        func made(_ all: [PopupRules.Rule]) -> [(rule: PopupRules.Rule, expression: NSRegularExpression?)] {
            all.compactMap { rule in
                guard let text = rule.expression else { return (rule, nil) }
                // One WebKit's own would take and this cannot read is let go.
                guard let expression = try? NSRegularExpression(pattern: text, options: [.caseInsensitive]) else { return nil }
                return (rule, expression)
            }
        }
        lists[name] = Ready(hosts: Set(rules.hosts), rules: made(rules.rules),
                            allowHosts: Set(rules.allowHosts), allow: made(rules.allow))
    }

    /// Whether a window a page on `opener` opened, now going to `url`, is
    /// one the lists say to stop. Web pages only.
    func blocks(_ url: URL?, from opener: URL?) -> Bool {
        guard !lists.isEmpty, let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        let address = url.absoluteString
        let names = Self.names(host)
        let source = opener?.host()?.lowercased()
        let sources = source.map(Self.names) ?? []
        // The same site as the one that opened it: its own page, never an
        // advertiser's, whatever a broad filter says.
        if let source, Vault.registrable(source) == Vault.registrable(host) { return false }

        func matches(_ entry: (rule: PopupRules.Rule, expression: NSRegularExpression?)) -> Bool {
            let rule = entry.rule
            if !rule.from.isEmpty, !rule.from.contains(where: sources.contains) { return false }
            if rule.notFrom.contains(where: sources.contains) { return false }
            guard let expression = entry.expression else { return true }
            return expression.firstMatch(in: address, range: NSRange(address.startIndex..., in: address)) != nil
        }
        guard lists.values.contains(where: { list in
            names.contains(where: list.hosts.contains) || list.rules.contains(where: matches)
        }) else { return false }
        return !lists.values.contains { list in
            names.contains(where: list.allowHosts.contains) || list.allow.contains(where: matches)
        }
    }

    /// `a.b.example.com` and every name it ends in, down to `example.com`.
    static func names(_ host: String) -> [String] {
        let parts = host.split(separator: ".")
        guard parts.count > 1 else { return [host] }
        return (0..<(parts.count - 1)).map { parts[$0...].joined(separator: ".") }
    }
}
