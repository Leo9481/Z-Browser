import UIKit
import WebKit

/// YouTube's own player in fullscreen, instead of the system's.
///
/// On an iPhone, YouTube's fullscreen button hands the video to the system
/// player (`webkitEnterFullscreen`), which has none of YouTube's controls:
/// captions, quality, audio track, autoplay. The web view supports element
/// fullscreen, which YouTube uses everywhere else, so this script sends that
/// request there: YouTube's page goes fullscreen and its own player lays
/// itself out for it. If the page doesn't go fullscreen within a moment,
/// the system player opens as before.
enum YouTubeFullscreen {
    static let handlerName = "zbVideoFullscreen"

    static func addScript(to controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentStart,
            // Embedded players live in frames of their own.
            forMainFrameOnly: false,
            in: .page
        ))
    }

    static let script = """
    (function () {
      if (window.__zbYouTubeFullscreen) return;
      window.__zbYouTubeFullscreen = true;
      if (!/(^|\\.)(youtube\\.com|youtube-nocookie\\.com)$/.test(location.hostname)) return;
      var proto = window.HTMLVideoElement && HTMLVideoElement.prototype;
      var original = proto && (proto.webkitEnterFullscreen || proto.webkitEnterFullScreen);
      if (!original) return;

      // What YouTube itself makes fullscreen where it uses the Fullscreen API:
      // the whole app, so its menus (the ⚙ sheet) still show; in an embed,
      // the player.
      function target(video) {
        return document.querySelector('ytm-app')
          || document.querySelector('ytd-app')
          || video.closest('#movie_player, .html5-video-player')
          || video.parentElement;
      }

      function enter() {
        var video = this;
        var args = arguments;
        function fallback() { return original.apply(video, args); }
        var element = target(video);
        var request = element && (element.requestFullscreen || element.webkitRequestFullscreen);
        var enabled = document.fullscreenEnabled || document.webkitFullscreenEnabled;
        if (!request || !enabled) return fallback();
        try {
          window.webkit.messageHandlers.\(handlerName).postMessage({
            landscape: !video.videoHeight || video.videoWidth >= video.videoHeight
          });
        } catch (e) {}
        var settled = false;
        function done() { settled = true; }
        document.addEventListener('fullscreenchange', done, { once: true });
        document.addEventListener('webkitfullscreenchange', done, { once: true });
        try {
          var result = request.call(element);
          if (result && typeof result.catch === 'function') {
            result.catch(function () { if (!settled) { settled = true; fallback(); } });
          }
        } catch (e) {
          settled = true;
          return fallback();
        }
        // Neither entered nor refused: the system player after all.
        setTimeout(function () {
          if (!settled && !(document.fullscreenElement || document.webkitFullscreenElement)) {
            settled = true;
            fallback();
          }
        }, 1000);
      }

      proto.webkitEnterFullscreen = enter;
      proto.webkitEnterFullScreen = enter;
    })();
    """

    /// The page's word on the video it is about to show fullscreen.
    final class Handler: NSObject, WKScriptMessageHandler {
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            let landscape = (message.body as? [String: Any])?["landscape"] as? Bool ?? true
            MainActor.assumeIsolated {
                PageFullscreenOrientation.shared.videoIsLandscape = landscape
            }
        }
    }
}

/// The iPhone app stands upright, except while a page is fullscreen: a
/// video then turns with the phone, and a landscape one turns sideways on
/// its own, as the system player does. The iPad turns freely anyway.
@MainActor
final class PageFullscreenOrientation {
    static let shared = PageFullscreenOrientation()

    /// What the app allows now; read by the app delegate.
    private(set) var allowsLandscape = false
    /// Said by the page just before it asks for fullscreen.
    var videoIsLandscape = true

    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    var supportedOrientations: UIInterfaceOrientationMask {
        guard isPhone else { return .all }
        return allowsLandscape ? .allButUpsideDown : .portrait
    }

    func fullscreenChanged(_ inFullscreen: Bool) {
        guard isPhone, inFullscreen != allowsLandscape else { return }
        allowsLandscape = inFullscreen
        let turnSideways = inFullscreen && videoIsLandscape
        if !inFullscreen { videoIsLandscape = true }
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            if turnSideways {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
            } else if !inFullscreen {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
    }
}

/// Only to say which way the app may turn (see `PageFullscreenOrientation`).
final class ZenAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { PageFullscreenOrientation.shared.supportedOrientations }
    }
}
