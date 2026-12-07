import CryptoKit
import Foundation

/// The network rules for userscripts, kept in one place.
enum UserScriptNetwork {
    /// Biggest script, `@require` or `@resource` downloaded.
    static let maxDownloadBytes = 5 * 1024 * 1024
    /// Biggest response handed to `GM_xmlhttpRequest`.
    static let maxResponseBytes = 20 * 1024 * 1024
    static let allowedMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    /// Headers a script may not set: the connection is the app's.
    static let forbiddenHeaders: Set<String> = [
        "host", "connection", "content-length", "transfer-encoding", "keep-alive", "upgrade", "te", "trailer", "expect",
    ]

    enum Failure: LocalizedError {
        case tooBig
        case redirectBlocked(URL)
        case integrity(URL)

        var errorDescription: String? {
            switch self {
            case .tooBig: return "The response is too big"
            case .redirectBlocked(let url): return "The redirect to \(url.host ?? url.absoluteString) isn\u{2019}t allowed"
            case .integrity(let url): return "\(url.lastPathComponent) doesn\u{2019}t match its hash"
            }
        }
    }

    /// A host on this device or the local network: loopback, link-local,
    /// private ranges and `.local` names.
    static func isLocal(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        if name == "localhost" || name.hasSuffix(".localhost") || name.hasSuffix(".local") || name.isEmpty { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, name, &v4) == 1 {
            let bytes = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            let (a, b) = (bytes[0], bytes[1])
            return a == 0 || a == 127 || a == 10 || (a == 172 && (16...31).contains(b))
                || (a == 192 && b == 168) || (a == 169 && b == 254) || (a == 100 && (64...127).contains(b))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, name, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes.dropLast().allSatisfy({ $0 == 0 }) { return true }  // :: and ::1
            if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 { return true }  // fe80::/10
            if bytes[0] & 0xFE == 0xFC { return true }  // fc00::/7
            // An IPv4 address written as IPv6 (::ffff:10.0.0.1).
            if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
                return isLocal("\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])")
            }
            return false
        }
        return false
    }

    /// Whether a script may reach [host]. With no `@connect` lines (or
    /// `@connect *`) it may reach any public site, as in Violentmonkey; with
    /// some, only those and their subdomains, `self` (the page's site) and
    /// the page's own host. Local addresses need `@connect localhost` or the
    /// address itself, unless the page is on that host.
    static func mayConnect(to host: String, connects: [String], pageHost: String?) -> Bool {
        let host = host.lowercased()
        if let pageHost, host == pageHost.lowercased() { return true }
        let named = connects.contains { rule in
            let rule = rule.lowercased()
            if rule == "self" || rule == "*" { return false }
            if rule == "localhost" { return isLocalLoopback(host) }
            let bare = rule.hasPrefix("*.") ? String(rule.dropFirst(2)) : rule
            guard !bare.isEmpty, !bare.hasPrefix(".") else { return false }
            return host == bare || host.hasSuffix("." + bare)
        }
        if named { return true }
        if isLocal(host) { return false }
        return connects.isEmpty || connects.contains("*")
    }

    private static func isLocalLoopback(_ host: String) -> Bool {
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return name == "localhost" || name == "::1" || name.hasPrefix("127.")
    }

    /// Checks [data] against a `#sha256=…` (or sha384, sha512) in [url]'s
    /// fragment, as Tampermonkey reads them: hex or base64. No hash, no check.
    static func matchesIntegrity(_ data: Data, url: URL) -> Bool {
        guard let fragment = url.fragment, !fragment.isEmpty else { return true }
        var checked = false
        for part in fragment.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let pieces = part.split(maxSplits: 1, whereSeparator: { $0 == "=" || $0 == "-" })
            guard pieces.count == 2 else { continue }
            let digest: Data
            switch pieces[0].lowercased() {
            case "sha256": digest = Data(SHA256.hash(data: data))
            case "sha384": digest = Data(SHA384.hash(data: data))
            case "sha512": digest = Data(SHA512.hash(data: data))
            default: continue
            }
            checked = true
            let expected = String(pieces[1])
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            if expected.lowercased() == hex || expected == digest.base64EncodedString() { return true }
        }
        return !checked
    }
}

/// One request, read as it arrives: it stops as soon as it grows past its
/// limit, and every redirect is checked before it is followed.
final class UserScriptTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let allows: @Sendable (URL) -> Bool
    private let lock = NSLock()
    private var received = Data()
    private var response: URLResponse?
    private var failure: Error?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var task: URLSessionDataTask?
    private var cancelled = false

    init(maxBytes: Int, allows: @escaping @Sendable (URL) -> Bool) {
        self.maxBytes = maxBytes
        self.allows = allows
    }

    func run(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> (Data, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                lock.lock()
                self.continuation = continuation
                self.task = task
                let stop = cancelled
                lock.unlock()
                if stop { task.cancel() } else { task.resume() }
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func fail(_ error: Error, _ task: URLSessionTask) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
        task.cancel()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, allows(url) else {
            fail(UserScriptNetwork.Failure.redirectBlocked(request.url ?? response.url ?? URL(fileURLWithPath: "/")), task)
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > Int64(maxBytes) {
            fail(UserScriptNetwork.Failure.tooBig, dataTask)
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.response = response
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        received.append(data)
        let tooBig = received.count > maxBytes
        lock.unlock()
        if tooBig { fail(UserScriptNetwork.Failure.tooBig, dataTask) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let result: Result<(Data, URLResponse), Error>
        if let failure {
            result = .failure(failure)
        } else if let error {
            result = .failure(error)
        } else if let response {
            result = .success((received, response))
        } else {
            result = .failure(URLError(.badServerResponse))
        }
        received = Data()
        lock.unlock()
        continuation?.resume(with: result)
    }
}
