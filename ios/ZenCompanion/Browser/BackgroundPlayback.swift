import WebKit

/// Videos and streams keep playing with the app closed or the phone locked,
/// as audio (the app's audio background mode keeps it running meanwhile).
///
/// Two things stop them otherwise, and the page script answers both, only
/// while something is playing:
/// - Sites pause themselves when the page is hidden: they are told it is
///   still in sight.
/// - WebKit pauses video as the app leaves: that pause is undone.
/// A pause later on, from the lock screen say, stays a pause.
enum BackgroundPlayback {
    static func addScript(to controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        ))
    }

    static let script = """
    (function () {
      if (window.__zbBackgroundPlay) return;
      Object.defineProperty(window, '__zbBackgroundPlay', { value: true, enumerable: false });

      var playing = new Set();
      var recentPauses = [];
      var keptVisible = false;
      var hiddenAt = 0;
      var GRACE = 1500;

      var proto = Document.prototype;
      var hiddenGetter = Object.getOwnPropertyDescriptor(proto, 'hidden');
      var stateGetter = Object.getOwnPropertyDescriptor(proto, 'visibilityState');
      function reallyHidden() {
        return hiddenGetter ? hiddenGetter.get.call(document) : false;
      }
      if (hiddenGetter && hiddenGetter.get) {
        Object.defineProperty(proto, 'hidden', {
          configurable: true, enumerable: hiddenGetter.enumerable,
          get: function () { return keptVisible ? false : hiddenGetter.get.call(this); }
        });
      }
      if (stateGetter && stateGetter.get) {
        Object.defineProperty(proto, 'visibilityState', {
          configurable: true, enumerable: stateGetter.enumerable,
          get: function () { return keptVisible ? 'visible' : stateGetter.get.call(this); }
        });
      }

      function resume(el) {
        if (!el.paused || el.ended) return;
        try { var p = el.play(); if (p && p.catch) p.catch(function () {}); } catch (e) {}
      }

      window.addEventListener('playing', function (e) {
        if (e.target instanceof HTMLMediaElement) playing.add(e.target);
      }, true);
      window.addEventListener('ended', function (e) { playing.delete(e.target); }, true);
      window.addEventListener('emptied', function (e) { playing.delete(e.target); }, true);
      window.addEventListener('pause', function (e) {
        var el = e.target;
        if (!(el instanceof HTMLMediaElement)) return;
        if (keptVisible && Date.now() - hiddenAt < GRACE) {
          // WebKit's own pause as the app leaves.
          setTimeout(function () { resume(el); }, 0);
          return;
        }
        if (playing.has(el)) recentPauses.push({ el: el, at: Date.now() });
        playing.delete(el);
        recentPauses = recentPauses.filter(function (p) { return Date.now() - p.at < GRACE; });
      }, true);

      window.addEventListener('visibilitychange', function (e) {
        if (reallyHidden()) {
          var now = Date.now();
          var paused = recentPauses.filter(function (p) { return now - p.at < GRACE; });
          if (!playing.size && !paused.length) return;
          keptVisible = true;
          hiddenAt = now;
          e.stopImmediatePropagation();
          paused.forEach(function (p) { playing.add(p.el); resume(p.el); });
          recentPauses = [];
        } else if (keptVisible) {
          // The site never saw the page go: it doesn't see it come back.
          keptVisible = false;
          e.stopImmediatePropagation();
        }
      }, true);
    })();
    """
}
