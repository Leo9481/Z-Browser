import Foundation
import WebKit

/// How far back "Clear browsing data" reaches.
enum BrowsingDataRange: String, CaseIterable, Identifiable {
    case lastHour, lastDay, lastWeek, everything

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lastHour: return String(localized: "Last hour")
        case .lastDay: return String(localized: "Last 24 hours")
        case .lastWeek: return String(localized: "Last 7 days")
        case .everything: return String(localized: "Everything")
        }
    }

    func start(now: Date = Date()) -> Date {
        switch self {
        case .lastHour: return now.addingTimeInterval(-3_600)
        case .lastDay: return now.addingTimeInterval(-86_400)
        case .lastWeek: return now.addingTimeInterval(-7 * 86_400)
        case .everything: return .distantPast
        }
    }
}

/// What "Clear browsing data" removes.
struct BrowsingDataKinds: OptionSet, Hashable {
    let rawValue: Int
    /// The pages in the browser's history.
    static let history = BrowsingDataKinds(rawValue: 1 << 0)
    /// Cookies and what sites store on the phone: sign-ins go with them.
    static let siteData = BrowsingDataKinds(rawValue: 1 << 1)
    /// Copies of pages and images kept to load them faster.
    static let cache = BrowsingDataKinds(rawValue: 1 << 2)
    /// The answers given to sites (camera, microphone, location, …).
    static let permissions = BrowsingDataKinds(rawValue: 1 << 3)

    static let standard: BrowsingDataKinds = [.history, .siteData, .cache]
}

/// Removes what the browser keeps of the reader's browsing: everything in a
/// time range from Settings, or everything of one site from the page menu.
/// Private tabs keep their own data apart and lose it when they close.
@MainActor
enum BrowsingData {
    nonisolated static let cacheTypes: Set<String> = [
        WKWebsiteDataTypeDiskCache,
        WKWebsiteDataTypeMemoryCache,
        WKWebsiteDataTypeOfflineWebApplicationCache,
        WKWebsiteDataTypeFetchCache,
    ]

    nonisolated static var siteDataTypes: Set<String> {
        WKWebsiteDataStore.allWebsiteDataTypes().subtracting(cacheTypes)
    }

    static func clear(_ kinds: BrowsingDataKinds, range: BrowsingDataRange, now: Date = Date()) async {
        let start = range.start(now: now)
        if kinds.contains(.history) {
            if range == .everything {
                BrowserHistoryStore.shared.removeAll()
            } else {
                BrowserHistoryStore.shared.removeVisits { $0.lastVisited >= start }
            }
        }
        var types = Set<String>()
        if kinds.contains(.siteData) { types.formUnion(siteDataTypes) }
        if kinds.contains(.cache) { types.formUnion(cacheTypes) }
        if !types.isEmpty {
            await WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: start)
        }
        // The answers carry no date: all of them go.
        if kinds.contains(.permissions) {
            SitePermissionStore.shared.removeAll()
        }
    }

    /// The site a host belongs to: its last two labels, or three under a
    /// country's second level (`bbc.co.uk`). An address is its own site.
    nonisolated static func site(of host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2, let last = labels.last, Int(last) == nil, !host.contains(":") else { return host }
        let secondLevel: Set<String> = ["co", "com", "org", "net", "gov", "ac", "edu", "ne", "or", "go"]
        let count = last.count == 2 && secondLevel.contains(labels[labels.count - 2]) ? 3 : 2
        return labels.suffix(count).joined(separator: ".")
    }

    nonisolated static func host(_ host: String, isIn site: String) -> Bool {
        let host = host.lowercased()
        return host == site || host.hasSuffix("." + site)
    }

    /// Everything the browser keeps of one site and its subdomains: cookies
    /// and stored data (so its sign-ins), cached files, history and the
    /// answers given to it. `store` is the page's own: a private tab's data
    /// lives apart from the others'.
    static func forget(site: String, in store: WKWebsiteDataStore) async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let matching = records.filter { host($0.displayName, isIn: site) }
        if !matching.isEmpty {
            await store.removeData(ofTypes: types, for: matching)
        }
        BrowserHistoryStore.shared.removeVisits { visit in
            guard let host = URL(string: visit.url)?.host else { return false }
            return Self.host(host, isIn: site)
        }
        SitePermissionStore.shared.removeHosts { Self.host($0, isIn: site) }
    }
}
