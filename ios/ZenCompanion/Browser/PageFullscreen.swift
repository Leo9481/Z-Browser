import UIKit
import WebKit

/// YouTube's own player in fullscreen, instead of the system's.
///
/// On an iPhone, YouTube's fullscreen button hands the video to the system
/// player (`webkitEnterFullscreen`), which has none of YouTube's controls:
/// captions, quality, audio track, autoplay. WebKit's element fullscreen
/// isn't there for it on an iPhone either, so the browser makes its own:
/// the player is laid over the whole page, the chrome and status bar go,
/// the phone may turn sideways, and YouTube is told its player is in
/// fullscreen, so it shows its own fullscreen controls. Its own button
/// leaves it. On YouTube itself only: an embedded player keeps the system's.
enum YouTubeFullscreen {
    static let handlerName = "zbVideoFullscreen"

    static func addScript(to controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentStart,
            // A player in a frame can't cover the screen from inside it.
            forMainFrameOnly: true,
            in: .page
        ))
    }

    static let script = """
    (function () {
      if (window.__zbYouTubeFullscreen) return;
      window.__zbYouTubeFullscreen = true;
      if (!/(^|\\.)youtube\\.com$/.test(location.hostname)) return;
      var proto = window.HTMLVideoElement && HTMLVideoElement.prototype;
      if (!proto || !(proto.webkitEnterFullscreen || proto.webkitEnterFullScreen)) return;

      var CLASS = 'zb-video-fullscreen';
      var current = null;

      function post(on, landscape) {
        try {
          window.webkit.messageHandlers.\(handlerName).postMessage({ fullscreen: on, landscape: landscape });
        } catch (e) {}
      }

      function addStyle() {
        if (document.getElementById(CLASS + '-style')) return;
        var style = document.createElement('style');
        style.id = CLASS + '-style';
        style.textContent =
          '.' + CLASS + '{position:fixed!important;top:0!important;left:0!important;right:0!important;bottom:0!important;' +
          'width:100vw!important;height:100vh!important;max-width:none!important;max-height:none!important;' +
          'margin:0!important;padding:0!important;transform:none!important;z-index:2147483000!important;background:#000!important}' +
          '.' + CLASS + ' video{width:100%!important;height:100%!important;object-fit:contain!important}' +
          'html.' + CLASS + '-on,html.' + CLASS + '-on body{overflow:hidden!important}' +
          // YouTube's menus (the gear's sheet, dialogs) stay above the player.
          'html.' + CLASS + '-on :is(bottom-sheet-container,ytm-bottom-sheet-renderer,.bottom-sheet-container,' +
          'ytm-menu-popup-renderer,tp-yt-paper-dialog,[role=dialog]){z-index:2147483600!important}';
        (document.head || document.documentElement).appendChild(style);
      }

      function playerOf(video) {
        return video.closest('#player-container-id, #movie_player, .html5-video-player') || video.parentElement || video;
      }

      function announce() {
        [document, current || document.documentElement].forEach(function (target) {
          ['fullscreenchange', 'webkitfullscreenchange'].forEach(function (name) {
            try { target.dispatchEvent(new Event(name, { bubbles: true })); } catch (e) {}
          });
        });
        window.dispatchEvent(new Event('resize'));
      }

      // YouTube reads these to know it is in fullscreen.
      function shim(name, value) {
        try {
          var native = Object.getOwnPropertyDescriptor(Document.prototype, name);
          Object.defineProperty(document, name, {
            configurable: true,
            get: function () {
              if (current) return value();
              return native && native.get ? native.get.call(document) : undefined;
            }
          });
        } catch (e) {}
      }
      shim('fullscreenElement', function () { return current; });
      shim('webkitFullscreenElement', function () { return current; });
      shim('webkitCurrentFullScreenElement', function () { return current; });
      shim('webkitIsFullScreen', function () { return true; });
      shim('fullscreen', function () { return true; });

      function enter(video) {
        if (current) return;
        addStyle();
        current = playerOf(video);
        current.classList.add(CLASS);
        document.documentElement.classList.add(CLASS + '-on');
        post(true, !video.videoHeight || video.videoWidth >= video.videoHeight);
        announce();
      }

      function exit() {
        if (!current) return false;
        current.classList.remove(CLASS);
        document.documentElement.classList.remove(CLASS + '-on');
        var was = current;
        current = null;
        post(false, true);
        announce();
        return was;
      }

      proto.webkitEnterFullscreen = proto.webkitEnterFullScreen = function () { enter(this); };

      var nativeVideoExit = proto.webkitExitFullscreen;
      proto.webkitExitFullscreen = proto.webkitExitFullScreen = function () {
        if (!exit() && nativeVideoExit) return nativeVideoExit.apply(this, arguments);
      };

      ['exitFullscreen', 'webkitExitFullscreen', 'webkitCancelFullScreen'].forEach(function (name) {
        var native = document[name];
        document[name] = function () {
          if (exit()) return Promise.resolve();
          return native ? native.apply(document, arguments) : Promise.resolve();
        };
      });

      // Leaving the page leaves fullscreen with it.
      window.addEventListener('pagehide', function () { exit(); });
    })();
    """

    /// The page's player went into or out of the browser's fullscreen.
    final class Handler: NSObject, WKScriptMessageHandler {
        private weak var model: MiniBrowserModel?

        init(model: MiniBrowserModel) {
            self.model = model
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            let on = body["fullscreen"] as? Bool ?? false
            let landscape = body["landscape"] as? Bool ?? true
            MainActor.assumeIsolated {
                if on { PageFullscreenOrientation.shared.videoIsLandscape = landscape }
                model?.videoFullscreen = on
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
