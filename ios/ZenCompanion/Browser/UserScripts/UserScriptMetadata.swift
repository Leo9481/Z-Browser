import Foundation

/// The header of a userscript, the `// ==UserScript==` block that names the
/// script and says where and how it runs. The same keys Tampermonkey,
/// Violentmonkey and Greasemonkey read, so scripts from Greasy Fork and
/// OpenUserJS install as they are.
struct UserScriptMetadata: Equatable {
    enum RunAt: String, Equatable {
        /// Before the page's own scripts.
        case documentStart = "document-start"
        /// Once the page's HTML is read (DOMContentLoaded).
        case documentEnd = "document-end"
        /// A moment after that: the default.
        case documentIdle = "document-idle"
    }

    var name: String
    var namespace: String?
    var version: String?
    var description: String?
    var author: String?
    var icon: URL?
    var homepage: URL?
    var matches: [String] = []
    var includes: [String] = []
    var excludes: [String] = []
    var runAt: RunAt = .documentIdle
    var grants: [String] = []
    /// Only in the page itself, never in its frames.
    var noFrames = false
    var requires: [URL] = []
    var resources: [String: URL] = [:]
    var updateURL: URL?
    var downloadURL: URL?
    /// `page`, `content` or `auto`, as Violentmonkey reads it.
    var injectInto: String?
    /// Hosts `GM_xmlhttpRequest` may reach besides the page's own.
    var connects: [String] = []
    /// `@name:it` and the like, by language code.
    var localizedNames: [String: String] = [:]
    var localizedDescriptions: [String: String] = [:]

    /// The name to show, in the app's language when the script has one.
    func displayName(language: String) -> String {
        localizedNames[language] ?? localizedNames[String(language.prefix(2))] ?? name
    }

    func displayDescription(language: String) -> String? {
        localizedDescriptions[language] ?? localizedDescriptions[String(language.prefix(2))] ?? description
    }

    /// The script asked for nothing beyond the page: it runs in the page's
    /// own JavaScript, as Tampermonkey runs `@grant none` scripts.
    var runsInPage: Bool {
        if injectInto == "content" { return false }
        let asked = grants.filter { $0 != "none" }
        return asked.isEmpty
    }

    /// Where the script would like to be updated from, if anywhere.
    var updateSource: URL? { updateURL ?? downloadURL }

    /// Whether the script asked for any of [names] with `@grant`.
    func hasGrant(_ names: Set<String>) -> Bool {
        grants.contains { names.contains($0) }
    }

    /// What [newer] asks for that this version doesn't: more sites, more
    /// `GM_*` functions, more hosts to reach, or more code pulled in. An
    /// update that asks for more waits for the reader to look at it.
    func addedPermissions(in newer: UserScriptMetadata) -> [String] {
        func added(_ new: [String], _ old: [String]) -> [String] {
            let known = Set(old)
            return new.filter { !known.contains($0) }
        }
        return added(newer.matches + newer.includes, matches + includes)
            + added(newer.grants.filter { $0 != "none" }, grants)
            + added(newer.connects.map { "@connect \($0)" }, connects.map { "@connect \($0)" })
            + added(newer.requires.map(\.absoluteString), requires.map(\.absoluteString))
            + (newer.injectInto == "page" && injectInto != "page" ? ["@inject-into page"] : [])
    }

    // MARK: - Reading

    /// The header of [source], or nil when it has none or no name.
    static func parse(_ source: String) -> UserScriptMetadata? {
        guard let start = source.range(of: "==UserScript=="),
              let end = source.range(of: "==/UserScript==", range: start.upperBound..<source.endIndex)
        else { return nil }
        var metadata = UserScriptMetadata(name: "")
        for rawLine in source[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("//") else { continue }
            line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("@") else { continue }
            let parts = line.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let key = parts.first.map({ String($0) }) else { continue }
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            metadata.read(key: key, value: value)
        }
        metadata.name = metadata.name.trimmingCharacters(in: .whitespaces)
        return metadata.name.isEmpty ? nil : metadata
    }

    private mutating func read(key: String, value: String) {
        let lowered = key.lowercased()
        if let colon = key.firstIndex(of: ":") {
            let base = key[..<colon].lowercased()
            let language = String(key[key.index(after: colon)...])
            guard !value.isEmpty, !language.isEmpty else { return }
            if base == "name" { localizedNames[language] = value }
            if base == "description" { localizedDescriptions[language] = value }
            return
        }
        switch lowered {
        case "name": if name.isEmpty { name = value }
        case "namespace": namespace = value
        case "version": version = value
        case "description": if description == nil { description = value }
        case "author": author = value
        case "icon", "iconurl", "defaulticon": icon = icon ?? URL(string: value)
        case "homepage", "homepageurl", "website", "source": homepage = homepage ?? URL(string: value)
        case "match": if !value.isEmpty { matches.append(value) }
        case "include": if !value.isEmpty { includes.append(value) }
        case "exclude", "exclude-match": if !value.isEmpty { excludes.append(value) }
        case "run-at": runAt = RunAt(rawValue: value) ?? (value == "document-body" ? .documentEnd : .documentIdle)
        case "grant": if !value.isEmpty { grants.append(value) }
        case "noframes": noFrames = true
        case "require": if let url = URL(string: value) { requires.append(url) }
        case "resource":
            let parts = value.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if parts.count == 2, let url = URL(string: String(parts[1]).trimmingCharacters(in: .whitespaces)) {
                resources[String(parts[0])] = url
            }
        case "updateurl": updateURL = URL(string: value)
        case "downloadurl", "installurl": downloadURL = URL(string: value)
        case "inject-into": injectInto = value.lowercased()
        case "connect": if !value.isEmpty { connects.append(value.lowercased()) }
        default: break
        }
    }

    // MARK: - Where it runs

    /// The script's address rules as regular expressions, written so both
    /// Swift and the page's JavaScript read them the same way.
    struct Rules: Equatable {
        var include: [Pattern]
        var exclude: [Pattern]

        struct Pattern: Equatable {
            var source: String
            var ignoresCase: Bool
        }
    }

    var rules: Rules {
        var include = matches.compactMap(Self.matchPattern)
        include += includes.compactMap(Self.includePattern)
        // No address rules at all: everywhere, as Greasemonkey reads it.
        if matches.isEmpty, includes.isEmpty {
            include = [Rules.Pattern(source: "^.*$", ignoresCase: false)]
        }
        let exclude = excludes.compactMap { rule in
            Self.matchPattern(rule) ?? Self.includePattern(rule)
        }
        return Rules(include: include, exclude: exclude)
    }

    /// Whether the script runs on [url].
    func runs(on url: URL) -> Bool {
        Self.runs(rules, on: url)
    }

    static func runs(_ rules: Rules, on url: URL) -> Bool {
        let address = withoutFragment(url)
        func hit(_ pattern: Rules.Pattern) -> Bool {
            guard let regex = RegexCache.shared.regex(for: pattern) else { return false }
            return regex.firstMatch(in: address, range: NSRange(address.startIndex..., in: address)) != nil
        }
        return rules.include.contains(where: hit) && !rules.exclude.contains(where: hit)
    }

    static func withoutFragment(_ url: URL) -> String {
        let text = url.absoluteString
        guard let hash = text.firstIndex(of: "#") else { return text }
        return String(text[..<hash])
    }

    /// A Chrome-style `@match` pattern (`*://*.example.com/path*`).
    static func matchPattern(_ pattern: String) -> Rules.Pattern? {
        if pattern == "<all_urls>" || pattern == "*" {
            return Rules.Pattern(source: "^(https?|file|ftp)://.*$", ignoresCase: true)
        }
        guard let schemeEnd = pattern.range(of: "://") else { return nil }
        let scheme = String(pattern[..<schemeEnd.lowerBound])
        let rest = pattern[schemeEnd.upperBound...]
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var host = String(rest[..<slash])
        var path = String(rest[slash...])
        if path.isEmpty { path = "/*" }

        let schemeRegex: String
        switch scheme {
        case "*": schemeRegex = "https?"
        case "http", "https", "file", "ftp": schemeRegex = scheme
        default: return nil
        }

        var hostRegex: String
        // A port in the pattern: any port matches, as in Chrome.
        if !host.hasPrefix("["), let colon = host.lastIndex(of: ":") {
            host = String(host[..<colon])
        }
        if host == "*" {
            // Host characters only: never `/`, `?`, `#` or `@`, so a query or
            // a sign-in part can't pass for the host (`https://evil.com?x=.example.com/`).
            hostRegex = "[^/?#@]*"
        } else if host.hasPrefix("*.") {
            hostRegex = "([^/?#@:]*\\.)?" + escape(String(host.dropFirst(2)))
        } else if host.contains("*") {
            return nil
        } else {
            hostRegex = escape(host)
        }
        if hostRegex.hasSuffix("\\.tld") {
            hostRegex = String(hostRegex.dropLast(5)) + tld
        }
        let pathRegex = path.split(separator: "*", omittingEmptySubsequences: false)
            .map { escape(String($0)) }
            .joined(separator: ".*")
        return Rules.Pattern(
            source: "^" + schemeRegex + "://" + (scheme == "file" ? "" : "([^/?#@]*@)?" + hostRegex + "(:[0-9]+)?") + pathRegex + "$",
            ignoresCase: true
        )
    }

    /// A Greasemonkey `@include` rule: a `/regular expression/`, or a glob
    /// where `*` is anything and `.tld` any top-level domain.
    static func includePattern(_ rule: String) -> Rules.Pattern? {
        if rule.count > 2, rule.hasPrefix("/"), let close = rule.lastIndex(of: "/"), close != rule.startIndex {
            let body = String(rule[rule.index(after: rule.startIndex)..<close])
            let flags = rule[rule.index(after: close)...]
            // A very long expression could stall every page load: left out.
            guard body.count <= maxRegexLength else { return nil }
            return Rules.Pattern(source: body, ignoresCase: flags.contains("i"))
        }
        var regex = rule.split(separator: "*", omittingEmptySubsequences: false)
            .map { escape(String($0)) }
            .joined(separator: ".*")
        regex = regex.replacingOccurrences(of: "\\.tld", with: tld)
        return Rules.Pattern(source: "^" + regex + "$", ignoresCase: true)
    }

    static let maxRegexLength = 1_000

    /// `.tld`: one label, or two short ones (`.co.uk`).
    private static let tld = "\\.([a-z]{2,63}|[a-z]{2,3}\\.[a-z]{2,3})"

    /// [text] with every character a regular expression gives meaning to
    /// escaped, the same in Swift and JavaScript.
    static func escape(_ text: String) -> String {
        var out = ""
        for character in text {
            if "\\^$.|?+()[]{}".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }
}

/// Addresses that hold a userscript to install.
enum UserScriptLinks {
    /// A secure web address ending in `.user.js`, as Greasy Fork's and
    /// OpenUserJS's Install buttons link to.
    static func isInstallLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        return url.path.lowercased().hasSuffix(".user.js")
    }
}

/// Compiled address rules, kept: pages load often and the rules rarely
/// change.
final class RegexCache: @unchecked Sendable {
    static let shared = RegexCache()
    private let lock = NSLock()
    private var table: [String: NSRegularExpression] = [:]
    private var broken: Set<String> = []

    func regex(for pattern: UserScriptMetadata.Rules.Pattern) -> NSRegularExpression? {
        let key = (pattern.ignoresCase ? "i:" : "s:") + pattern.source
        lock.lock()
        defer { lock.unlock() }
        if let regex = table[key] { return regex }
        if broken.contains(key) { return nil }
        guard let regex = try? NSRegularExpression(
            pattern: pattern.source,
            options: pattern.ignoresCase ? [.caseInsensitive] : []
        ) else {
            broken.insert(key)
            return nil
        }
        if table.count > 2_000 { table.removeAll() }
        table[key] = regex
        return regex
    }
}
