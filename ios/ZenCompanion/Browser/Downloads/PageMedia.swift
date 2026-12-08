import Foundation
import WebKit

/// A video, sound or stream a page loaded, found the way FetchV finds them on
/// desktop, so it can be downloaded or recorded from the browser menu.
struct DetectedMedia: Identifiable, Equatable {
    enum Kind: String {
        case hls, dash, video, audio
    }

    var id: URL { url }
    let url: URL
    let kind: Kind
    /// The page that played it: the frame's own address when a frame did,
    /// so its requests carry what the frame's player sends.
    let pageURL: URL?
    let pageTitle: String
    /// A stream known only by an address that looks like a playlist (no
    /// `.m3u8` in the name, as some players serve them): listed once its
    /// playlist reads, dropped if it isn't one.
    var isGuess = false
}

/// Watches pages for media without changing them: it reads the requests the
/// page has made (Resource Timing) and the address of each video and audio
/// element as it loads. No page function is wrapped, so a page can't tell the
/// browser apart by it (see `FingerprintShield`). A stream a page fetches
/// only once it plays is found once playback starts, as with FetchV.
enum PageMedia {
    static let handlerName = "zbMedia"
    /// The most a page can list, so a page that loads hundreds of clips
    /// doesn't flood the sheet.
    static let limit = 60

    @MainActor static func addScript(to controller: WKUserContentController) {
        guard DownloadManager.shared.findsMedia else { return }
        controller.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            // Apart from the page's own scripts: a page can neither see the
            // finder nor post to it, so it can't list addresses of its own.
            in: .defaultClient
        ))
    }

    /// What a media address is, from its file name; nil for anything else,
    /// including the small pieces streams are made of.
    static func kind(of url: URL) -> DetectedMedia.Kind? {
        guard url.scheme == "https" || url.scheme == "http" else { return nil }
        let name = url.lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        switch ext {
        case "m3u8": return .hls
        case "mpd": return .dash
        case "mp4", "m4v", "mov", "webm", "mkv":
            // Pieces of a stream, not whole videos.
            let piece = ["init", "seg", "chunk", "frag", "part", "range"].contains { name.contains($0) }
            return piece ? nil : .video
        case "mp3", "m4a", "ogg", "oga", "opus", "flac", "wav":
            return .audio
        default:
            return nil
        }
    }

    final class Handler: NSObject, WKScriptMessageHandler {
        private weak var model: MiniBrowserModel?

        init(model: MiniBrowserModel) {
            self.model = model
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let isMain = message.frameInfo.isMainFrame
            let frameURL = message.frameInfo.request.url
            MainActor.assumeIsolated {
                guard let model, let text = body["url"] as? String, let url = URL(string: text) else { return }
                let known = PageMedia.kind(of: url)
                let guess = known == nil && body["guess"] as? Bool == true && PageMedia.looksLikePlaylist(url)
                guard let kind = known ?? (guess ? .hls : nil) else { return }
                guard !model.pageMedia.contains(where: { $0.url == url }), model.pageMedia.count < PageMedia.limit else { return }
                let title = isMain ? (body["title"] as? String ?? "") : ""
                let frame = frameURL.flatMap { $0.scheme?.lowercased() == "https" ? $0 : nil }
                model.pageMedia.append(DetectedMedia(
                    url: url,
                    kind: kind,
                    pageURL: isMain ? model.pageURL : (frame ?? model.pageURL),
                    pageTitle: title.isEmpty ? model.pageTitle : title,
                    isGuess: guess
                ))
            }
        }
    }

    /// An address a player may load a playlist from without naming it
    /// `.m3u8`: "m3u8" somewhere in it, or a path part called playlist,
    /// manifest or master (`https://host/playlist/803138?token=…`).
    static func looksLikePlaylist(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        if url.absoluteString.lowercased().contains("m3u8") { return true }
        let parts = url.path.lowercased().split(separator: "/")
        return parts.contains { ["playlist", "manifest", "master"].contains(String($0)) }
    }

    /// Printable ASCII and not too long, as real ones are.
    static func isPlausibleUserAgent(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 512 && text.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
    }

    static let script = """
    (function () {
      'use strict';
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handlerName);
      if (!handler) return;
      var seen = new Set();
      var pattern = /\\.(m3u8|mpd|mp4|m4v|mov|webm|mkv|mp3|m4a|ogg|oga|opus|flac|wav)(?:[?#]|$)/i;
      // Asked for by the page's own requests, or given to a video element,
      // with an address that may be a playlist without the name: checked in
      // the app before it's listed.
      var maybe = /m3u8|(^|\\/)(playlist|manifest|master)(\\/|$)/i;
      function report(address, requested) {
        if (!address || typeof address !== 'string') return;
        if (address.indexOf('blob:') === 0 || address.indexOf('data:') === 0) return;
        var absolute;
        try { absolute = new URL(address, location.href).href; } catch (e) { return; }
        var path = absolute.split('#')[0];
        try { path = new URL(absolute).pathname; } catch (e) {}
        var named = pattern.test(path);
        var guess = !named && requested && absolute.indexOf('https:') === 0 && maybe.test(absolute.split('#')[0]);
        if (!named && !guess) return;
        if (seen.has(absolute)) return;
        seen.add(absolute);
        var message = { url: absolute, title: document.title || '' };
        if (guess) message.guess = true;
        try { handler.postMessage(message); } catch (e) {}
      }
      function element(target) {
        if (!target || !target.tagName) return;
        var tag = target.tagName.toLowerCase();
        if (tag !== 'video' && tag !== 'audio') return;
        // What a player hands to the element is what it plays: an address
        // without .m3u8 may still be its playlist (iOS's own player loads it).
        report(target.currentSrc || target.src, true);
        var sources = target.querySelectorAll ? target.querySelectorAll('source[src]') : [];
        for (var i = 0; i < sources.length; i++) report(sources[i].src, true);
      }
      ['loadstart', 'loadedmetadata', 'play'].forEach(function (type) {
        document.addEventListener(type, function (event) { element(event.target); }, true);
      });
      try {
        var observer = new PerformanceObserver(function (list) {
          list.getEntries().forEach(function (entry) {
            report(entry.name, entry.initiatorType === 'xmlhttprequest' || entry.initiatorType === 'fetch');
          });
        });
        observer.observe({ type: 'resource', buffered: true });
      } catch (e) {}
      function scan() {
        var media = document.querySelectorAll('video, audio');
        for (var i = 0; i < media.length; i++) element(media[i]);
      }
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', scan, { once: true });
      } else {
        scan();
      }
    })();
    """

    // MARK: - Links on the page

    /// One downloadable link the page shows, for the link grabber.
    struct Link: Identifiable, Hashable {
        enum Category: String, CaseIterable {
            case video, audio, image, archive, document, app, other
        }

        var id: URL { url }
        let url: URL
        let text: String
        let category: Category

        var fileName: String { DownloadManager.fileName(from: url) }
    }

    /// Every link (and large picture) on the page that points at a file, by
    /// kind, as JDownloader's link grabber collects them.
    @MainActor
    static func links(in webView: WKWebView) async -> [Link] {
        let script = """
        (function () {
          var out = [];
          var anchors = document.querySelectorAll('a[href]');
          for (var i = 0; i < anchors.length && out.length < 2000; i++) {
            out.push([anchors[i].href, (anchors[i].innerText || anchors[i].title || '').trim().slice(0, 120)]);
          }
          var images = document.images;
          for (var j = 0; j < images.length && out.length < 3000; j++) {
            if (images[j].naturalWidth >= 300 || images[j].naturalHeight >= 300) {
              out.push([images[j].currentSrc || images[j].src, images[j].alt || '']);
            }
          }
          return out;
        })();
        """
        // Read apart from the page's scripts, which can't change what
        // links say there.
        let raw = (try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)) as? [[Any]] ?? []
        var seen = Set<URL>()
        var result: [Link] = []
        for entry in raw {
            guard let text = entry.first as? String, let url = URL(string: text),
                  url.scheme == "https" || url.scheme == "http",
                  let category = category(of: url), seen.insert(url).inserted else { continue }
            result.append(Link(url: url, text: entry.count > 1 ? (entry[1] as? String ?? "") : "", category: category))
        }
        return result
    }

    static func category(of url: URL) -> Link.Category? {
        let ext = (url.lastPathComponent.lowercased() as NSString).pathExtension
        switch ext {
        case "mp4", "m4v", "mov", "webm", "mkv", "avi", "m3u8": return .video
        case "mp3", "m4a", "aac", "ogg", "opus", "flac", "wav": return .audio
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "avif", "svg", "tif", "tiff", "bmp": return .image
        case "zip", "rar", "7z", "gz", "tgz", "tar", "bz2", "xz", "zst": return .archive
        case "pdf", "epub", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "txt", "csv", "rtf", "pages", "numbers", "key": return .document
        case "ipa", "apk", "dmg", "exe", "msi", "pkg", "deb", "appimage", "iso", "img": return .app
        case "", "html", "htm", "php", "asp", "aspx", "jsp", "cgi", "shtml", "xhtml", "js", "css", "json", "xml": return nil
        default: return ext.count <= 5 ? .other : nil
        }
    }
}

/// What a stream's playlist says, for the media sheet: its qualities, whether
/// it's live, and how long it runs.
struct StreamInfo: Equatable {
    struct Quality: Identifiable, Equatable {
        var id: URL { url }
        let label: String
        let url: URL
        let audioURL: URL?
        let bandwidth: Int
    }

    var qualities: [Quality] = []
    var isLive = false
    var duration: Double = 0
    var isProtected = false

    /// Reads the playlist (and the first quality's, for live and length).
    static func load(_ url: URL, headers: RequestHeaders) async throws -> StreamInfo {
        let made = await MainActor.run { BrowserVPN.shared.userScriptConfiguration(for: [url, headers.page]) }
        guard let configuration = made else { throw URLError(.notConnectedToInternet) }
        let session = URLSession(configuration: configuration, delegate: RedirectGuard(headers: headers), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        func text(_ address: URL) async throws -> String {
            let (data, response) = try await session.data(for: headers.request(address))
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw HTTPError(status: http.statusCode)
            }
            return String(decoding: data, as: UTF8.self)
        }
        var info = StreamInfo()
        switch HLSPlaylist.parse(try await text(url), base: url) {
        case .multivariant(let variants, let audio):
            info.qualities = variants.map {
                Quality(label: $0.label, url: $0.url, audioURL: HLSPlaylist.audio(for: $0, in: audio)?.url, bandwidth: $0.bandwidth)
            }
            if let first = variants.first,
               case .media(let media) = HLSPlaylist.parse(try await text(first.url), base: first.url) {
                info.isLive = media.isLive
                info.duration = media.duration
                info.isProtected = media.isProtected
            }
        case .media(let media):
            info.qualities = [Quality(label: String(localized: "Original"), url: url, audioURL: nil, bandwidth: 0)]
            info.isLive = media.isLive
            info.duration = media.duration
            info.isProtected = media.isProtected
        case nil:
            throw StreamTransfer.Failure.notAPlaylist
        }
        return info
    }
}
