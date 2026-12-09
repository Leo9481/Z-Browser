import Foundation

/// The headers a download sends, worked out again for every address it asks
/// for, as the browser itself would: the page's cookies only where they
/// apply, and the page's full address only to the page's own site. A
/// stream's pieces and keys often come from other servers, and a download
/// can be sent on (redirected) anywhere; none of those get the page's
/// cookies unless they're that cookie's own site.
///
/// Memory only, never on disk.
struct RequestHeaders: @unchecked Sendable {
    // `@unchecked`: HTTPCookie is immutable, so sharing it is safe.

    var userAgent: String?
    /// The page that showed the link.
    var page: URL?
    /// The page's cookie jar when the download was added. Each request picks
    /// out the ones that apply to its own address.
    var cookies: [HTTPCookie] = []
    /// A file link the reader chose, as when a link is opened: another
    /// site's address may get its cookies (not SameSite=Strict ones). Off
    /// for what a page's player asks for (a stream's playlist, pieces,
    /// keys): WebKit sends another site's cookies with none of those, so
    /// neither does a download (nor a check of a guessed playlist, which a
    /// page could point anywhere).
    var isNavigation = false

    /// The headers for one request to `url`.
    func fields(for url: URL) -> [String: String] {
        var result: [String: String] = ["Accept": "*/*"]
        if let userAgent { result["User-Agent"] = userAgent }
        if let page, page.scheme?.lowercased() == "https", url.scheme?.lowercased() == "https",
           let origin = Self.origin(of: page) {
            result["Origin"] = origin
            // Browsers' default (strict-origin-when-cross-origin): the whole
            // address to the same site, only the site to others.
            result["Referer"] = Self.origin(of: url) == origin ? Self.referrer(page) : origin + "/"
        }
        // As the browser would: another site's address gets its cookies only
        // for a link opened (`isNavigation`), and never SameSite=Strict ones.
        let crossSite = page.map { BrowsingData.site(of: $0.host) != BrowsingData.site(of: url.host) } ?? false
        let applying = cookies.filter { cookie in
            guard DownloadManager.cookie(cookie, appliesTo: url) else { return false }
            guard crossSite else { return true }
            return isNavigation && cookie.sameSitePolicy != .sameSiteStrict
        }
        if let value = HTTPCookie.requestHeaderFields(with: applying)["Cookie"], !value.isEmpty {
            result["Cookie"] = value
        }
        return result
    }

    /// A request for `url` with its headers.
    func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        for (name, value) in fields(for: url) { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    /// A redirect, with the headers of its new address in place of the old
    /// address's (other headers, such as Range, stay). Nil, so the redirect
    /// isn't followed, when it leaves HTTPS.
    func redirected(_ request: URLRequest) -> URLRequest? {
        guard let url = request.url, url.scheme?.lowercased() == "https" else { return nil }
        var result = request
        for name in ["Cookie", "Referer", "Origin", "User-Agent", "Accept"] {
            result.setValue(nil, forHTTPHeaderField: name)
        }
        for (name, value) in fields(for: url) { result.setValue(value, forHTTPHeaderField: name) }
        return result
    }

    /// The page's address as a Referer: without a sign-in name or password
    /// in it, nor the part after "#", which browsers never send.
    static func referrer(_ page: URL) -> String {
        guard var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return (origin(of: page) ?? "") + "/" }
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        return parts.string ?? (origin(of: page) ?? "") + "/"
    }

    /// `https://host` (with its port when it isn't the usual one).
    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        if let port = url.port, !(scheme == "https" && port == 443) && !(scheme == "http" && port == 80) {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}

/// Gives each redirect its own headers (`RequestHeaders.redirected`), for
/// sessions whose requests run with async/await.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let headers: RequestHeaders

    init(headers: RequestHeaders) {
        self.headers = headers
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(headers.redirected(request))
    }
}
