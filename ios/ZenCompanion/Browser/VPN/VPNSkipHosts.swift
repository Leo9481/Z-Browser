import Foundation
import WebKit

/// On a site that skips the VPN, finds where its video player loads from, so
/// the reader can let those sites skip it too: a player usually sits in a
/// frame of another site and streams from a third, and the video still
/// fails if they go through the VPN. Asked first, never added by itself:
/// any frame of the page reports, an ad's included.
///
/// Only frames with a video or sound element report, and only the sites of
/// their frame, their requests by script and their media: not every
/// script, picture or style a page loads, which would take common services
/// off the VPN for every site. Runs apart from the page's scripts, which
/// can't see it or post to it.
enum VPNSkipHosts {
    static let handlerName = "zbVPNSkip"
    /// The most hosts one message carries.
    static let messageLimit = 50

    @MainActor static func addScript(to controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .defaultClient
        ))
    }

    final class Handler: NSObject, WKScriptMessageHandler {
        private weak var model: MiniBrowserModel?

        init(model: MiniBrowserModel) {
            self.model = model
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [Any] else { return }
            let hosts = body.prefix(VPNSkipHosts.messageLimit)
                .compactMap { $0 as? String }
                .filter(VPNSkipHosts.isPlausibleHost)
            guard !hosts.isEmpty else { return }
            MainActor.assumeIsolated {
                guard let model, let page = model.currentURL?.host,
                      BrowserVPN.shared.skipsNow(host: page) else { return }
                let owners = BrowserVPN.shared.newCompanions(hosts, toSiteOf: page)
                guard !owners.isEmpty else { return }
                // Any frame can report (an ad's too): the reader decides.
                model.vpnCompanionsFound(owners)
            }
        }
    }

    /// A host name as a URL gives it: letters, digits, dots and dashes.
    static func isPlausibleHost(_ host: String) -> Bool {
        !host.isEmpty && host.utf8.count <= 253 && host.contains(".")
            && host.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" }
    }

    static let script = """
    (function () {
      'use strict';
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handlerName);
      if (!handler) return;
      var seen = new Set(), pending = [], timer = null, playing = false, held = [];
      // Requests that can carry a video: by script (a stream's pieces),
      // media elements, frames, and the unlabelled kind.
      var kinds = { xmlhttprequest: 1, fetch: 1, video: 1, audio: 1, iframe: 1, other: 1 };
      function send() {
        timer = null;
        var hosts = pending.splice(0, pending.length);
        if (hosts.length) { try { handler.postMessage(hosts); } catch (e) {} }
      }
      function add(address) {
        if (!playing) { if (held.length < 500) held.push(address); return; }
        var host;
        try { host = new URL(address, location.href).hostname; } catch (e) { return; }
        if (!host || seen.has(host)) return;
        seen.add(host);
        pending.push(host);
        if (!timer) timer = setTimeout(send, 500);
      }
      // A player: from then on this frame reports, with what came before.
      function found() {
        if (playing) return;
        playing = true;
        add(location.href);
        held.splice(0, held.length).forEach(add);
      }
      ['loadstart', 'play'].forEach(function (type) {
        document.addEventListener(type, function (event) {
          var tag = event.target && event.target.tagName;
          if (tag === 'VIDEO' || tag === 'AUDIO') found();
        }, true);
      });
      try {
        new PerformanceObserver(function (list) {
          list.getEntries().forEach(function (entry) {
            if (kinds[entry.initiatorType]) add(entry.name);
          });
        }).observe({ type: 'resource', buffered: true });
      } catch (e) {}
      function scan() { if (document.querySelector('video, audio')) found(); }
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', scan, { once: true });
      } else {
        scan();
      }
    })();
    """
}
