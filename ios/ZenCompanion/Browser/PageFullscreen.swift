import UIKit
import WebKit

/// YouTube's own player in fullscreen, instead of the system's.
///
/// On an iPhone, YouTube's fullscreen button hands the video to the system
/// player (`webkitEnterFullscreen`), which has none of YouTube's controls:
/// captions, quality, audio track, autoplay. An iPhone's web view refuses
/// the page fullscreen of its own, so the browser makes one: the player is
/// laid over the whole page, the browser's chrome and the status bar go (the
/// browser's fullscreen, with its exit button), and the phone may turn
/// sideways. YouTube isn't told: it keeps its player as it is, and its
/// fullscreen button, pressed again, comes back out. Only on YouTube itself;
/// an embedded player keeps the system's.
enum YouTubeFullscreen {
    static let handlerName = "zbVideoFullscreen"
    static let exitScript = "window.__zbExitVideoFullscreen && window.__zbExitVideoFullscreen();"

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

      var ON = 'zb-vfs-on', PLAYER = 'zb-vfs-player', PATH = 'zb-vfs-path';
      var current = null;
      var path = [];

      function post(on, landscape) {
        try {
          window.webkit.messageHandlers.\(handlerName).postMessage({ fullscreen: on, landscape: landscape });
        } catch (e) {}
      }

      function addStyle() {
        if (document.getElementById('zb-vfs-style')) return;
        var css = [
          'html.' + ON + ',html.' + ON + ' body{overflow:hidden!important;background:#000!important}',
          // The player's ancestors stop trapping it: a transform, a filter
          // or a z-index there would keep it inside the page's layout.
          'html.' + ON + ' .' + PATH + '{transform:none!important;filter:none!important;contain:none!important;' +
            'will-change:auto!important;z-index:auto!important;clip-path:none!important;overflow:visible!important}',
          'html.' + ON + ' .' + PLAYER + '{position:fixed!important;top:0!important;left:0!important;right:auto!important;bottom:auto!important;' +
            'width:100vw!important;height:100vh!important;max-width:none!important;max-height:none!important;' +
            'margin:0!important;padding:0!important;transform:none!important;z-index:2147483000!important;background:#000!important}',
          // The player and its controls fill the box.
          'html.' + ON + ' .' + PLAYER + ' :is(#player,#movie_player,.html5-video-player,.html5-video-container,' +
            '#player-control-container,ytm-custom-control,.player-controls-content){position:absolute!important;' +
            'top:0!important;left:0!important;width:100%!important;height:100%!important;max-width:none!important;' +
            'max-height:none!important;margin:0!important;padding:0!important}',
          'html.' + ON + ' .' + PLAYER + ' video{position:absolute!important;top:0!important;left:0!important;' +
            'width:100%!important;height:100%!important;object-fit:contain!important}',
          // The site's own bars, which would sit over the player.
          'html.' + ON + ' :is(ytm-mobile-topbar-renderer,header.mobile-topbar-header,ytm-pivot-bar-renderer,#masthead-container){display:none!important}',
          // YouTube's menus (the gear's sheet, dialogs) stay above the player.
          'html.' + ON + ' :is(bottom-sheet-container,ytm-bottom-sheet-renderer,.bottom-sheet-container,' +
            'ytm-menu-popup-renderer,tp-yt-paper-dialog,[role=dialog]){z-index:2147483600!important}'
        ].join('\\n');
        var style = document.createElement('style');
        style.id = 'zb-vfs-style';
        style.textContent = css;
        (document.head || document.documentElement).appendChild(style);
      }

      // On m.youtube the controls sit beside the player, not inside it: the
      // box that holds both goes fullscreen.
      function playerOf(video) {
        var holder = document.getElementById('player-container-id');
        if (holder && holder.contains(video)) return holder;
        return video.closest('#movie_player, .html5-video-player') || video.parentElement || video;
      }

      function resized() {
        try { window.dispatchEvent(new Event('resize')); } catch (e) {}
      }

      // The page reaches under the screen's rounded corners and the island
      // too, as the system player does; put back on the way out.
      var viewportMeta = null, viewportBefore = null;
      function coverViewport(on) {
        if (on) {
          viewportMeta = document.querySelector('meta[name=viewport]');
          if (!viewportMeta) return;
          viewportBefore = viewportMeta.getAttribute('content') || '';
          if (!/viewport-fit/.test(viewportBefore)) {
            viewportMeta.setAttribute('content', viewportBefore + (viewportBefore ? ',' : '') + 'viewport-fit=cover');
          }
        } else if (viewportMeta && viewportBefore !== null) {
          viewportMeta.setAttribute('content', viewportBefore);
          viewportMeta = null;
          viewportBefore = null;
        }
      }

      function enter(video) {
        addStyle();
        coverViewport(true);
        current = playerOf(video);
        path = [];
        for (var node = current.parentElement; node && node !== document.documentElement; node = node.parentElement) {
          node.classList.add(PATH);
          path.push(node);
        }
        current.classList.add(PLAYER);
        document.documentElement.classList.add(ON);
        landscapeVideo = !video.videoHeight || video.videoWidth >= video.videoHeight;
        wentSideways = false;
        post(true, landscapeVideo);
        resized();
      }

      // A sideways video turned back upright leaves fullscreen, as in the
      // YouTube app.
      var landscapeVideo = true;
      var wentSideways = false;
      var portrait = window.matchMedia && window.matchMedia('(orientation: portrait)');
      function orientationChanged() {
        if (!current) return;
        if (!portrait.matches) { wentSideways = true; return; }
        if (landscapeVideo && wentSideways) exit();
      }
      if (portrait) {
        if (portrait.addEventListener) portrait.addEventListener('change', orientationChanged);
        else if (portrait.addListener) portrait.addListener(orientationChanged);
      }

      // Two fingers zoom and move the picture alone; YouTube's controls stay
      // as they are, and one finger still reaches them.
      var zoom = { scale: 1, x: 0, y: 0 };
      var pinch = null;
      function videoIn() { return current && current.querySelector('video'); }
      function applyZoom() {
        var video = videoIn();
        if (!video) return;
        if (zoom.scale <= 1.001) {
          video.style.removeProperty('transform');
          video.style.removeProperty('transform-origin');
          return;
        }
        video.style.setProperty('transform-origin', '0 0', 'important');
        video.style.setProperty('transform',
          'translate(' + zoom.x + 'px,' + zoom.y + 'px) scale(' + zoom.scale + ')', 'important');
      }
      function resetZoom() {
        zoom = { scale: 1, x: 0, y: 0 };
        pinch = null;
        applyZoom();
      }
      function distance(t) {
        return Math.hypot(t[0].clientX - t[1].clientX, t[0].clientY - t[1].clientY) || 1;
      }
      function middle(t) {
        return { x: (t[0].clientX + t[1].clientX) / 2, y: (t[0].clientY + t[1].clientY) / 2 };
      }
      document.addEventListener('touchstart', function (event) {
        if (!current || event.touches.length !== 2) return;
        pinch = { d: distance(event.touches), m: middle(event.touches), scale: zoom.scale, x: zoom.x, y: zoom.y };
        event.preventDefault();
        event.stopPropagation();
      }, { passive: false, capture: true });
      document.addEventListener('touchmove', function (event) {
        if (!current || !pinch || event.touches.length !== 2) return;
        event.preventDefault();
        event.stopPropagation();
        var video = videoIn();
        if (!video) return;
        var scale = Math.min(5, Math.max(1, pinch.scale * distance(event.touches) / pinch.d));
        var m = middle(event.touches);
        // The point under the fingers stays under them.
        var x = m.x - (pinch.m.x - pinch.x) / pinch.scale * scale;
        var y = m.y - (pinch.m.y - pinch.y) / pinch.scale * scale;
        // The picture inside the element, without its black bars: once it is
        // larger than the screen it is kept against the edges, so the bars
        // leave; while smaller it stays centred.
        var w = video.clientWidth, h = video.clientHeight;
        var vw = video.videoWidth || w, vh = video.videoHeight || h;
        var fit = Math.min(w / vw, h / vh);
        var pw = vw * fit, ph = vh * fit;
        var px = (w - pw) / 2, py = (h - ph) / 2;
        function clampAxis(t, size, start, length) {
          if (length * scale >= size) return Math.min(-start * scale, Math.max(size - (start + length) * scale, t));
          return (size - length * scale) / 2 - start * scale;
        }
        zoom = {
          scale: scale,
          x: clampAxis(x, w, px, pw),
          y: clampAxis(y, h, py, ph)
        };
        applyZoom();
      }, { passive: false, capture: true });
      document.addEventListener('touchend', function (event) {
        if (!pinch || event.touches.length >= 2) return;
        pinch = null;
        if (zoom.scale < 1.03) resetZoom();
      }, { capture: true });
      // WebKit's own pinch would zoom the whole page, controls and all.
      ['gesturestart', 'gesturechange'].forEach(function (name) {
        document.addEventListener(name, function (event) {
          if (current) event.preventDefault();
        }, { passive: false, capture: true });
      });
      window.addEventListener('resize', function () { if (current && !pinch) resetZoom(); });

      function exit() {
        if (!current) return;
        resetZoom();
        coverViewport(false);
        current.classList.remove(PLAYER);
        path.forEach(function (node) { node.classList.remove(PATH); });
        path = [];
        document.documentElement.classList.remove(ON);
        current = null;
        post(false, true);
        resized();
        // Once the phone has turned back.
        setTimeout(resized, 400);
      }

      // YouTube's fullscreen button: in, and pressed again, out.
      proto.webkitEnterFullscreen = proto.webkitEnterFullScreen = function () {
        if (current) exit(); else enter(this);
      };
      window.__zbExitVideoFullscreen = exit;
      // Leaving the page leaves fullscreen with it.
      window.addEventListener('pagehide', exit);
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

/// Which way the iPhone app may turn. The browser (a page, or the tab
/// overview) turns with the phone; the rest of the app stands upright. A
/// landscape video in fullscreen turns sideways on its own, as the system
/// player does. The iPad turns freely anyway.
@MainActor
final class PageFullscreenOrientation {
    static let shared = PageFullscreenOrientation()

    /// `UIDevice.orientation` stays unknown until something asks iOS for it:
    /// without this, a video ending with the phone held sideways turned the
    /// app upright anyway.
    private init() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    }

    /// The browser is on screen.
    private var browserShown = false
    /// A page's video is in the browser's fullscreen.
    private var videoFullscreen = false
    /// Said by the page just before it asks for fullscreen.
    var videoIsLandscape = true

    /// What the app allows now; read by the app delegate.
    var allowsLandscape: Bool { browserShown || videoFullscreen }

    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    var supportedOrientations: UIInterfaceOrientationMask {
        guard isPhone else { return .all }
        return allowsLandscape ? .allButUpsideDown : .portrait
    }

    func browserVisibilityChanged(_ shown: Bool) {
        guard isPhone, shown != browserShown else { return }
        browserShown = shown
        update(turnSideways: false)
    }

    func fullscreenChanged(_ inFullscreen: Bool) {
        guard isPhone, inFullscreen != videoFullscreen else { return }
        videoFullscreen = inFullscreen
        let turnSideways = inFullscreen && videoIsLandscape
        if !inFullscreen { videoIsLandscape = true }
        update(turnSideways: turnSideways)
    }

    /// Tells the windows what they may do now, and turns the app when it has
    /// to: sideways for a landscape video; upright when landscape is no
    /// longer allowed, or when a video that turned the app on its own ends
    /// while the phone is held upright.
    private func update(turnSideways: Bool) {
        let heldSideways = UIDevice.current.orientation.isLandscape
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            if turnSideways {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
            } else if !allowsLandscape || !heldSideways {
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
