import AVFoundation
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

/// Keeps the app running for a while after it leaves the screen, so the open
/// page stays as it was: iOS otherwise freezes the browser at once and may
/// end the page for memory, and coming back means loading it again.
///
/// It plays silence, mixed with other audio, which keeps the app awake under
/// its audio background mode. After the time chosen in Settings (20 minutes
/// unless changed) it stops and iOS takes over.
@MainActor
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()
    static let minutesKey = "browser.keepPagesOpenMinutes"
    static let defaultMinutes = 20
    /// The choices in Settings; 0 is off.
    static let choices = [0, 5, 10, 20, 30, 60]

    static var minutes: Int {
        UserDefaults.standard.object(forKey: minutesKey) == nil
            ? defaultMinutes
            : max(0, UserDefaults.standard.integer(forKey: minutesKey))
    }

    private var player: AVAudioPlayer?
    private var stopTask: Task<Void, Never>?

    private init() {}

    func start() {
        let minutes = Self.minutes
        guard player == nil, minutes > 0 else { return }
        let session = AVAudioSession.sharedInstance()
        // Mixed: music from another app keeps playing, and the browser
        // doesn't take over the lock screen. A page already playing has set
        // its own.
        if session.category != .playback {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? session.setActive(true)
        guard let player = try? AVAudioPlayer(data: Self.silence) else { return }
        player.numberOfLoops = -1
        player.volume = 0.01
        guard player.play() else { return }
        self.player = player
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    /// Back in the app, or the time is up. The audio session stays as it is:
    /// a video playing in the background must not stop with it.
    func stop() {
        stopTask?.cancel()
        stopTask = nil
        player?.stop()
        player = nil
    }

    /// One second of silence, 8 kHz 16-bit mono WAV.
    private static let silence: Data = {
        let rate: UInt32 = 8_000
        let samples = Data(count: Int(rate) * 2)
        var data = Data()
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + samples.count).littleEndian)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16).littleEndian)
        append(UInt16(1).littleEndian)
        append(UInt16(1).littleEndian)
        append(rate.littleEndian)
        append((rate * 2).littleEndian)
        append(UInt16(2).littleEndian)
        append(UInt16(16).littleEndian)
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(samples.count).littleEndian)
        data.append(samples)
        return data
    }()
}
