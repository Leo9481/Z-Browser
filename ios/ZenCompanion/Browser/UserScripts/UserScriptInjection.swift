import Foundation
import UIKit
import WebKit

/// Puts the installed userscripts on a page.
///
/// - A script that asks for no `GM_*` functions (`@grant none`) runs in the
///   page's own JavaScript, as Tampermonkey runs it, so it can reach the
///   page's variables.
/// - Any other runs in a content world of its own, where only it and
///   Z-Browser can see its `GM_*` functions and the bridge behind them. The
///   page shares the DOM with it but can't reach its code, its saved values
///   or its network requests.
///
/// Each script checks its own frame's address against its `@match`,
/// `@include` and `@exclude` rules before anything runs.
enum UserScriptInjection {
    static let handlerName = "zbUserScript"

    static func world(for id: UUID) -> WKContentWorld {
        .world(name: "ZBUserScript-\(id.uuidString)")
    }

    /// Adds [scripts] to [controller], with the bridge each isolated one
    /// needs. Safe to call again: old bridges are replaced.
    @MainActor
    static func add(_ scripts: [UserScript], store: UserScriptStore, to controller: WKUserContentController, model: MiniBrowserModel) {
        for script in scripts {
            let inPage = script.metadata.runsInPage
            if !inPage {
                let scriptWorld = world(for: script.id)
                controller.removeScriptMessageHandler(forName: handlerName, contentWorld: scriptWorld)
                controller.addScriptMessageHandler(
                    UserScriptBridge(scriptID: script.id, model: model),
                    contentWorld: scriptWorld,
                    name: handlerName
                )
            }
            controller.addUserScript(WKUserScript(
                source: source(for: script, values: inPage ? [:] : store.values(for: script.id), bridged: !inPage),
                injectionTime: script.metadata.runAt == .documentStart ? .atDocumentStart : .atDocumentEnd,
                forMainFrameOnly: script.metadata.noFrames,
                in: inPage ? .page : world(for: script.id)
            ))
        }
    }

    /// The page script for [script]: its address check, its `GM_*` API and
    /// then its own code (and what it requires), run at its `@run-at` time.
    static func source(for script: UserScript, values: [String: String], bridged: Bool) -> String {
        let metadata = script.metadata
        let rules = metadata.rules
        func rulesJSON(_ patterns: [UserScriptMetadata.Rules.Pattern]) -> [[Any]] {
            patterns.map { [$0.source, $0.ignoresCase] }
        }
        let info: [String: Any] = [
            "key": script.id.uuidString.replacingOccurrences(of: "-", with: ""),
            "name": metadata.name,
            "include": rulesJSON(rules.include),
            "exclude": rulesJSON(rules.exclude),
            "resources": script.resources,
            "info": gmInfo(for: script, bridged: bridged),
        ]
        let start: String
        switch metadata.runAt {
        case .documentStart, .documentEnd:
            start = "run();"
        case .documentIdle:
            start = """
            if (document.readyState === 'loading') {
              document.addEventListener('DOMContentLoaded', function () { setTimeout(run, 0); }, { once: true });
            } else {
              setTimeout(run, 0);
            }
            """
        }
        return prelude
            .replacingOccurrences(of: "__INFO__", with: json(info))
            .replacingOccurrences(of: "__VALUES__", with: json(values))
            .replacingOccurrences(of: "__BRIDGED__", with: bridged ? "true" : "false")
            + "\n  function run() {\n    try {\n      (function (" + apiNames.joined(separator: ", ") + ") {\n"
            + script.requires.joined(separator: "\n;\n")
            + "\n;\n"
            + script.source
            + "\n      }).call(window, " + apiNames.joined(separator: ", ") + ");\n"
            + "    } catch (e) { console.error('[' + meta.name + ']', e); }\n  }\n"
            + start
            + "\n})();\n"
    }

    /// `GM_info`, as Tampermonkey shapes it.
    static func gmInfo(for script: UserScript, bridged: Bool) -> [String: Any] {
        let metadata = script.metadata
        return [
            "script": [
                "name": metadata.name,
                "namespace": metadata.namespace ?? "",
                "version": metadata.version ?? "",
                "description": metadata.description ?? "",
                "author": metadata.author ?? "",
                "matches": metadata.matches,
                "includes": metadata.includes,
                "excludes": metadata.excludes,
                "grant": metadata.grants,
                "runAt": metadata.runAt.rawValue,
                "noframes": metadata.noFrames,
                "resources": metadata.resources.map { ["name": $0.key, "url": $0.value.absoluteString] },
                "uuid": script.id.uuidString,
            ],
            "scriptMetaStr": header(of: script.source),
            "scriptHandler": "Z-Browser",
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "injectInto": bridged ? "content" : "page",
        ]
    }

    /// The header block alone, for `GM_info.scriptMetaStr`.
    static func header(of source: String) -> String {
        guard let start = source.range(of: "// ==UserScript=="),
              let end = source.range(of: "// ==/UserScript==", range: start.upperBound..<source.endIndex)
        else { return "" }
        return String(source[start.lowerBound..<end.upperBound])
    }

    private static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        // Safe inside a script: these two end a line in JavaScript.
        return text
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// What a script sees, as the parameters its code runs inside.
    static let apiNames = [
        "GM", "GM_info", "GM_getValue", "GM_setValue", "GM_deleteValue", "GM_listValues",
        "GM_getValues", "GM_setValues", "GM_deleteValues",
        "GM_addValueChangeListener", "GM_removeValueChangeListener",
        "GM_addStyle", "GM_addElement", "GM_xmlhttpRequest", "GM_openInTab", "GM_setClipboard",
        "GM_notification", "GM_registerMenuCommand", "GM_unregisterMenuCommand",
        "GM_getResourceText", "GM_getResourceURL", "GM_log", "unsafeWindow",
    ]

    private static let prelude = #"""
    (function () {
      var meta = __INFO__;
      var address = String(location.href).split('#')[0];
      function hit(rule) {
        try { return new RegExp(rule[0], rule[1] ? 'i' : '').test(address); } catch (e) { return false; }
      }
      if (!meta.include.some(hit) || meta.exclude.some(hit)) return;
      var flag = '__zbUserScript_' + meta.key;
      if (window[flag]) return;
      try { Object.defineProperty(window, flag, { value: true }); } catch (e) {}

      var bridged = __BRIDGED__;
      var handler = bridged && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.zbUserScript;
      function send(body) {
        if (!handler) return Promise.reject(new Error('Not available to scripts with @grant none'));
        return handler.postMessage(body);
      }
      function quiet(promise) { promise.catch(function () {}); }

      var store = __VALUES__;
      function parse(text, fallback) {
        if (text === undefined || text === null) return fallback;
        try { return JSON.parse(text); } catch (e) { return fallback; }
      }
      var listeners = {}, nextListener = 0;
      function changed(key, oldText, newText) {
        Object.keys(listeners).forEach(function (id) {
          var listener = listeners[id];
          if (listener && listener.key === key) {
            try { listener.fn(key, parse(oldText), parse(newText), false); } catch (e) { console.error(e); }
          }
        });
      }
      function GM_getValue(key, fallback) { return parse(store[key], fallback); }
      function GM_setValue(key, value) {
        key = String(key);
        var text = JSON.stringify(value);
        if (text === undefined) { GM_deleteValue(key); return; }
        var old = store[key];
        store[key] = text;
        quiet(send({ op: 'set', key: key, value: text }));
        if (old !== text) changed(key, old, text);
      }
      function GM_deleteValue(key) {
        key = String(key);
        var old = store[key];
        delete store[key];
        quiet(send({ op: 'set', key: key, value: null }));
        if (old !== undefined) changed(key, old, undefined);
      }
      function GM_listValues() { return Object.keys(store); }
      function GM_getValues(keys) {
        var out = {};
        if (Array.isArray(keys)) {
          keys.forEach(function (key) { if (key in store) out[key] = parse(store[key]); });
        } else {
          Object.keys(keys || {}).forEach(function (key) { out[key] = key in store ? parse(store[key]) : keys[key]; });
        }
        return out;
      }
      function GM_setValues(values) { Object.keys(values || {}).forEach(function (key) { GM_setValue(key, values[key]); }); }
      function GM_deleteValues(keys) { (keys || []).forEach(GM_deleteValue); }
      function GM_addValueChangeListener(key, fn) {
        var id = ++nextListener;
        listeners[id] = { key: String(key), fn: fn };
        return id;
      }
      function GM_removeValueChangeListener(id) { delete listeners[id]; }

      function GM_addStyle(css) {
        var style = document.createElement('style');
        style.textContent = String(css);
        (document.head || document.documentElement).appendChild(style);
        return style;
      }
      function GM_addElement(parent, tag, attributes) {
        if (typeof parent === 'string') { attributes = tag; tag = parent; parent = null; }
        var element = document.createElement(tag);
        Object.keys(attributes || {}).forEach(function (name) {
          if (name === 'textContent') element.textContent = attributes[name];
          else element.setAttribute(name, attributes[name]);
        });
        (parent || document.head || document.body || document.documentElement).appendChild(element);
        return element;
      }
      function GM_log() {
        console.log.apply(console, ['[' + meta.name + ']'].concat([].slice.call(arguments)));
      }
      function GM_openInTab(url, options) {
        var background = typeof options === 'boolean' ? options
          : !!(options && (options.active === false || options.loadInBackground));
        var target;
        try { target = new URL(url, location.href).href; } catch (e) { target = String(url); }
        quiet(send({ op: 'open', url: target, background: background }));
        return { closed: false, close: function () {}, onclose: null };
      }
      function GM_setClipboard(data) { quiet(send({ op: 'clipboard', text: String(data) })); }
      function GM_notification(details, title, image, onclick) {
        var text = typeof details === 'string' ? details : (details && (details.text || details.title)) || '';
        var heading = (details && typeof details === 'object' && details.title) || title || '';
        var tap = (details && typeof details === 'object') ? details.onclick : onclick;
        send({ op: 'notify', text: String(text), title: String(heading), action: !!tap })
          .then(function (tapped) { if (tapped && tap) tap(); }, function () {});
      }
      var commands = {}, nextCommand = 0;
      function GM_registerMenuCommand(name, fn) {
        var id = ++nextCommand;
        commands[id] = { name: String(name), fn: fn };
        return id;
      }
      function GM_unregisterMenuCommand(id) { delete commands[id]; }
      function GM_getResourceText(name) {
        var text = meta.resources[name];
        return text === undefined ? null : text;
      }
      function GM_getResourceURL(name) {
        var text = meta.resources[name];
        if (text === undefined) return null;
        return 'data:text/plain;charset=utf-8;base64,' + btoa(unescape(encodeURIComponent(text)));
      }

      function toBase64(buffer) {
        var bytes = new Uint8Array(buffer), out = '';
        for (var i = 0; i < bytes.length; i += 0x8000) {
          out += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
        }
        return btoa(out);
      }
      function fromBase64(text) {
        var raw = atob(text), bytes = new Uint8Array(raw.length);
        for (var i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
        return bytes;
      }
      function body(data) {
        if (data === undefined || data === null) return Promise.resolve(null);
        if (typeof data === 'string') return Promise.resolve({ text: data });
        if (typeof URLSearchParams !== 'undefined' && data instanceof URLSearchParams) {
          return Promise.resolve({ text: data.toString(), type: 'application/x-www-form-urlencoded;charset=UTF-8' });
        }
        if (data instanceof Blob || data instanceof ArrayBuffer || ArrayBuffer.isView(data) || data instanceof FormData) {
          var response = new Response(data);
          return response.arrayBuffer().then(function (buffer) {
            return { base64: toBase64(buffer), type: response.headers.get('content-type') };
          });
        }
        return Promise.resolve({ text: String(data) });
      }
      function GM_xmlhttpRequest(details) {
        details = details || {};
        var aborted = false;
        var type = details.responseType || '';
        var url;
        try { url = new URL(details.url, location.href).href; } catch (e) { url = String(details.url); }
        function call(name, value) {
          if (typeof details[name] === 'function') {
            try { details[name].call(details, value); } catch (e) { console.error('[' + meta.name + ']', e); }
          }
        }
        var promise = body(details.data).then(function (payload) {
          return send({
            op: 'xhr', method: String(details.method || 'GET').toUpperCase(), url: url,
            headers: details.headers || {}, body: payload, timeout: Number(details.timeout) || 0,
            binary: type === 'arraybuffer' || type === 'blob'
          });
        }).then(function (reply) {
          if (aborted) return undefined;
          if (!reply || reply.error) {
            var failure = {
              error: reply ? reply.error : 'failed', status: 0, statusText: '', finalUrl: url,
              readyState: 4, responseHeaders: '', responseText: '', response: null, context: details.context
            };
            call(reply && reply.error === 'timeout' ? 'ontimeout' : 'onerror', failure);
            call('onloadend', failure);
            throw failure;
          }
          var response = {
            status: reply.status, statusText: reply.statusText, finalUrl: reply.finalUrl,
            responseHeaders: reply.headers, readyState: 4, context: details.context
          };
          if (reply.base64 !== undefined && reply.base64 !== null) {
            var bytes = fromBase64(reply.base64);
            response.response = type === 'blob' ? new Blob([bytes], { type: reply.mime || '' }) : bytes.buffer;
            response.responseText = '';
          } else {
            var text = reply.text || '';
            response.responseText = text;
            if (type === 'json') {
              try { response.response = JSON.parse(text); } catch (e) { response.response = null; }
            } else if (type === 'document') {
              try { response.response = new DOMParser().parseFromString(text, 'text/html'); } catch (e) { response.response = null; }
            } else {
              response.response = text;
            }
          }
          call('onreadystatechange', response);
          call('onprogress', response);
          call('onload', response);
          call('onloadend', response);
          return response;
        }, function (error) {
          if (aborted) return undefined;
          var failure = { error: String(error && error.message || error), status: 0, finalUrl: url, readyState: 4, context: details.context };
          call('onerror', failure);
          call('onloadend', failure);
          throw failure;
        });
        quiet(promise);
        return {
          abort: function () { if (!aborted) { aborted = true; call('onabort', {}); } },
          __promise: promise
        };
      }

      var GM_info = meta.info;
      var GM = {
        info: GM_info,
        getValue: function (key, fallback) { return Promise.resolve(GM_getValue(key, fallback)); },
        setValue: function (key, value) { return Promise.resolve(GM_setValue(key, value)); },
        deleteValue: function (key) { return Promise.resolve(GM_deleteValue(key)); },
        listValues: function () { return Promise.resolve(GM_listValues()); },
        getValues: function (keys) { return Promise.resolve(GM_getValues(keys)); },
        setValues: function (values) { return Promise.resolve(GM_setValues(values)); },
        deleteValues: function (keys) { return Promise.resolve(GM_deleteValues(keys)); },
        addValueChangeListener: function (key, fn) { return Promise.resolve(GM_addValueChangeListener(key, fn)); },
        removeValueChangeListener: function (id) { return Promise.resolve(GM_removeValueChangeListener(id)); },
        addStyle: function (css) { return Promise.resolve(GM_addStyle(css)); },
        addElement: GM_addElement,
        xmlHttpRequest: function (details) { return GM_xmlhttpRequest(details).__promise; },
        openInTab: GM_openInTab,
        setClipboard: function (data) { return Promise.resolve(GM_setClipboard(data)); },
        notification: function (details, title, image, onclick) { return Promise.resolve(GM_notification(details, title, image, onclick)); },
        registerMenuCommand: GM_registerMenuCommand,
        unregisterMenuCommand: GM_unregisterMenuCommand,
        getResourceText: function (name) { return Promise.resolve(GM_getResourceText(name)); },
        getResourceUrl: function (name) { return Promise.resolve(GM_getResourceURL(name)); },
        log: GM_log
      };
      var unsafeWindow = window;
    """#
}

/// Answers one isolated script's `GM_*` calls. It knows which script it
/// serves, so a message can't speak for another one.
final class UserScriptBridge: NSObject, WKScriptMessageHandlerWithReply {
    let scriptID: UUID
    private weak var model: MiniBrowserModel?

    /// Biggest response handed to a script.
    static let maxResponseBytes = 20 * 1024 * 1024

    init(scriptID: UUID, model: MiniBrowserModel) {
        self.scriptID = scriptID
        self.model = model
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        let worldName = UserScriptInjection.world(for: scriptID).name
        guard message.world.name == worldName, let body = message.body as? [String: Any] else {
            replyHandler(nil, "Not allowed")
            return
        }
        let pageURL = message.frameInfo.request.url
        MainActor.assumeIsolated {
            let store = UserScriptStore.shared
            guard let script = store.script(scriptID), script.enabled else {
                replyHandler(nil, "This userscript is off")
                return
            }
            switch body["op"] as? String {
            case "set":
                guard let key = body["key"] as? String else { replyHandler(nil, nil); return }
                store.setValue(body["value"] as? String, forKey: key, script: scriptID)
                replyHandler(true, nil)
            case "open":
                guard let text = body["url"] as? String, let url = URL(string: text),
                      let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                      let model
                else { replyHandler(false, nil); return }
                model.host?.openInNewPage(url, from: model)
                replyHandler(true, nil)
            case "clipboard":
                UIPasteboard.general.string = body["text"] as? String ?? ""
                replyHandler(true, nil)
            case "notify":
                let text = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let title = (body["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let shown = [title, text].filter { !$0.isEmpty }.joined(separator: ": ")
                guard let model, !shown.isEmpty else { replyHandler(false, nil); return }
                let name = script.metadata.displayName(language: AppLanguage.current)
                let line = "\(name) · \(shown)"
                if body["action"] as? Bool == true {
                    var answered = false
                    model.showNotice(
                        line, symbol: "curlybraces", actionTitle: String(localized: "Open"),
                        action: { answered = true; replyHandler(true, nil) },
                        onIgnore: { if !answered { replyHandler(false, nil) } }
                    )
                } else {
                    model.showNotice(line, symbol: "curlybraces")
                    replyHandler(false, nil)
                }
            case "xhr":
                request(body, script: script, pageURL: pageURL, reply: replyHandler)
            default:
                replyHandler(nil, "Unknown call")
            }
        }
    }

    /// `GM_xmlhttpRequest`: made by the app, so the page's own rules about
    /// other sites don't apply, through the Browser VPN while it's on. No
    /// cookies go with it. A script that lists `@connect` hosts may only
    /// reach those and the page's own site.
    @MainActor
    private func request(
        _ body: [String: Any], script: UserScript, pageURL: URL?,
        reply: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let text = body["url"] as? String, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased()
        else { reply(["error": "Only web addresses can be requested"], nil); return }
        guard Self.mayConnect(to: host, connects: script.metadata.connects, pageHost: pageURL?.host?.lowercased()) else {
            reply(["error": "\(host) isn\u{2019}t in this script\u{2019}s @connect list"], nil)
            return
        }
        guard let session = BrowserVPN.shared.iconSession() else {
            reply(["error": "The Browser VPN isn\u{2019}t connected"], nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = body["method"] as? String ?? "GET"
        let timeout = (body["timeout"] as? Double ?? 0) / 1000
        request.timeoutInterval = timeout > 0 ? timeout : 30
        for (name, value) in body["headers"] as? [String: Any] ?? [:] {
            request.setValue("\(value)", forHTTPHeaderField: name)
        }
        if let payload = body["body"] as? [String: Any] {
            if let text = payload["text"] as? String {
                request.httpBody = Data(text.utf8)
            } else if let base64 = payload["base64"] as? String {
                request.httpBody = Data(base64Encoded: base64)
            }
            if let type = payload["type"] as? String, request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue(type, forHTTPHeaderField: "Content-Type")
            }
        }
        let binary = body["binary"] as? Bool ?? false
        Task {
            do {
                let (data, response) = try await session.data(for: request)
                guard data.count <= Self.maxResponseBytes else {
                    reply(["error": "The response is too big"], nil)
                    return
                }
                let http = response as? HTTPURLResponse
                let headers = (http?.allHeaderFields ?? [:])
                    .map { "\($0.key): \($0.value)" }
                    .joined(separator: "\r\n")
                var result: [String: Any] = [
                    "status": http?.statusCode ?? 200,
                    "statusText": HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 200),
                    "finalUrl": response.url?.absoluteString ?? url.absoluteString,
                    "headers": headers,
                    "mime": response.mimeType ?? "",
                ]
                if binary {
                    result["base64"] = data.base64EncodedString()
                } else {
                    let encoding = response.textEncodingName
                        .map { CFStringConvertIANACharSetNameToEncoding($0 as CFString) }
                        .map { String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding($0)) }
                    result["text"] = String(data: data, encoding: encoding ?? .utf8)
                        ?? String(decoding: data, as: UTF8.self)
                }
                reply(result, nil)
            } catch let error as URLError where error.code == .timedOut {
                reply(["error": "timeout"], nil)
            } catch {
                reply(["error": error.localizedDescription], nil)
            }
        }
    }

    /// Whether a script may reach [host]. With no `@connect` lines it may
    /// reach any site, as in Violentmonkey; with some, only those (and their
    /// subdomains), `self` (the page's site) and the page's own host.
    static func mayConnect(to host: String, connects: [String], pageHost: String?) -> Bool {
        if connects.isEmpty || connects.contains("*") { return true }
        if let pageHost, host == pageHost { return true }
        return connects.contains { rule in
            if rule == "self" { return pageHost == host }
            if rule == "localhost" { return host == "localhost" || host == "127.0.0.1" }
            let bare = rule.hasPrefix("*.") ? String(rule.dropFirst(2)) : rule
            return host == bare || host.hasSuffix("." + bare)
        }
    }
}
