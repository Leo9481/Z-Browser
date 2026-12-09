import Foundation
import WebKit

/// On a site that skips the VPN, finds where its video player loads from, so
/// the reader can let those sites skip it too: a player usually sits in a
/// frame of another site and streams from a third, and the video still
/// fails if they go through the VPN. Asked first, never added by itself:
/// any frame of the page reports, an ad's included.
///
/// Only frames with a video or sound element report, and only the sites of
/// their frame, their requests by script and their media (with the servers
/// a stream's playlist lists): not every script, picture or style a page
/// loads. The page around a player also names the player's frame, for a
/// player that can't start through the VPN. Runs apart from the page's scripts, which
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
      var lists = new Set();
      // Requests that can carry a video: by script (a stream's pieces),
      // media elements, frames, and the unlabelled kind.
      var kinds = { xmlhttprequest: 1, fetch: 1, video: 1, audio: 1, iframe: 1, other: 1 };
      function send() {
        timer = null;
        var hosts = pending.splice(0, pending.length);
        if (hosts.length) { try { handler.postMessage(hosts); } catch (e) {} }
      }
      function report(address) {
        var host;
        try { host = new URL(address, location.href).hostname; } catch (e) { return; }
        if (!host || seen.has(host)) return;
        seen.add(host);
        pending.push(host);
        if (!timer) timer = setTimeout(send, 500);
      }
      function add(address) {
        if (!playing) { if (held.length < 500) held.push(address); return; }
        report(address);
      }
      // A player: from then on this frame reports, with what came before.
      function found() {
        if (playing) return;
        playing = true;
        add(location.href);
        held.splice(0, held.length).forEach(add);
      }
      // A stream iOS plays itself: its pieces never show up as requests
      // here, so its playlist is read for the servers they come from (and
      // one variant's, when it lists variants). Only playlists: anything
      // else is dropped as soon as its type is known.
      function playlist(address, depth) {
        if (lists.size >= 4 || lists.has(address) || !/^https?:/i.test(address)) return;
        lists.add(address);
        var stop = typeof AbortController === 'function' ? new AbortController() : null;
        fetch(address, { credentials: 'include', signal: stop && stop.signal }).then(function (response) {
          var type = (response.headers.get('content-type') || '').toLowerCase();
          if (response.ok && (type.indexOf('mpegurl') >= 0 || type.indexOf('m3u') >= 0
              || address.toLowerCase().indexOf('.m3u8') >= 0)) return response.text();
          if (stop) stop.abort();
          return '';
        }).then(function (text) {
          if (text.slice(0, 7) !== '#EXTM3U') return;
          var variants = [], nextIsVariant = false;
          text.split('\\n').forEach(function (line) {
            line = line.trim();
            var uri = null, isList = false;
            if (!line) return;
            if (line.charAt(0) !== '#') {
              uri = line; isList = nextIsVariant; nextIsVariant = false;
            } else {
              if (line.indexOf('#EXT-X-STREAM-INF') === 0) nextIsVariant = true;
              var at = line.indexOf('URI="'), end = at >= 0 ? line.indexOf('"', at + 5) : -1;
              if (end > at) { uri = line.slice(at + 5, end); isList = line.indexOf('#EXT-X-MEDIA') === 0; }
            }
            if (!uri) return;
            var full;
            try { full = new URL(uri, address).href; } catch (e) { return; }
            report(full);
            if (isList && variants.length < 2) variants.push(full);
          });
          if (depth === 0) variants.forEach(function (v) { playlist(v, 1); });
        }).catch(function () {});
      }
      ['loadstart', 'play'].forEach(function (type) {
        document.addEventListener(type, function (event) {
          var media = event.target, tag = media && media.tagName;
          if (tag !== 'VIDEO' && tag !== 'AUDIO') return;
          found();
          var source = media.currentSrc || media.src;
          if (source && source.indexOf('blob:') !== 0 && typeof fetch === 'function') {
            report(source);
            playlist(source, 0);
          }
        }, true);
      });
      try {
        new PerformanceObserver(function (list) {
          list.getEntries().forEach(function (entry) {
            if (kinds[entry.initiatorType]) add(entry.name);
          });
        }).observe({ type: 'resource', buffered: true });
      } catch (e) {}
      // A player's frame, one allowed to go full screen or play by itself,
      // is reported by the page around it: a player that can't start
      // through the VPN never reports itself.
      var players = 'iframe[allowfullscreen], iframe[webkitallowfullscreen], iframe[allow*="fullscreen"], iframe[allow*="autoplay"], iframe[allow*="encrypted-media"]';
      function frames(node) {
        if (!node || node.nodeType !== 1) return;
        if (node.tagName === 'IFRAME') { if (node.src && node.matches(players)) report(node.src); return; }
        if (node.querySelectorAll) node.querySelectorAll(players).forEach(function (f) { if (f.src) report(f.src); });
      }
      function scan() {
        if (document.querySelector('video, audio')) found();
        frames(document.documentElement);
      }
      try {
        new MutationObserver(function (changes) {
          changes.forEach(function (change) {
            if (change.type === 'attributes') { frames(change.target); return; }
            change.addedNodes.forEach(frames);
          });
        }).observe(document.documentElement, {
          childList: true, subtree: true, attributes: true, attributeFilter: ['src', 'allow', 'allowfullscreen']
        });
      } catch (e) {}
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', scan, { once: true });
      } else {
        scan();
      }
    })();
    """
}
