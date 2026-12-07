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
///   or its network requests, and the bridge only answers the calls its
///   `@grant` lines ask for.
///
/// Each script checks its own frame's address against its `@match`,
/// `@include` and `@exclude` rules before anything runs. Its data reaches
/// the page script as arguments, never pasted into its text.
enum UserScriptInjection {
    static let handlerName = "zbUserScript"

    static func world(for id: UUID) -> WKContentWorld {
        .world(name: "ZBUserScript-\(id.uuidString)")
    }

    /// The bridges on one content controller.
    struct Bridges {
        var controller: ObjectIdentifier?
        var ids: Set<UUID> = []
    }

    /// Adds [scripts] to [controller], with the bridge each isolated one
    /// needs, and removes the bridges of scripts no longer there.
    @MainActor
    static func add(
        _ scripts: [UserScript], store: UserScriptStore, to controller: WKUserContentController,
        model: MiniBrowserModel, bridges: inout Bridges
    ) {
        if bridges.controller != ObjectIdentifier(controller) {
            bridges = Bridges(controller: ObjectIdentifier(controller))
        }
        let needed = Set(scripts.filter { !$0.metadata.runsInPage }.map(\.id))
        for id in bridges.ids.subtracting(needed) {
            controller.removeScriptMessageHandler(forName: handlerName, contentWorld: world(for: id))
        }
        for id in needed.subtracting(bridges.ids) {
            controller.addScriptMessageHandler(
                UserScriptBridge(scriptID: id, model: model),
                contentWorld: world(for: id),
                name: handlerName
            )
        }
        bridges.ids = needed
        for script in scripts {
            let inPage = script.metadata.runsInPage
            controller.addUserScript(WKUserScript(
                source: source(
                    for: script,
                    values: inPage ? [:] : store.values(for: script.id, isPrivate: model.isPrivate),
                    bridged: !inPage
                ),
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
        // One pass, nothing replaced: the script's own text and its data
        // are joined as they are, and the data goes in as arguments.
        return prelude
            + "\n  function run() {\n    try {\n      (function (" + apiNames.joined(separator: ", ") + ") {\n"
            + script.requires.joined(separator: "\n;\n")
            + "\n;\n"
            + script.source
            + "\n      }).call(window, " + apiNames.joined(separator: ", ") + ");\n"
            + "    } catch (e) { console.error('[' + meta.name + ']', e); }\n  }\n"
            + start
            + "\n})(" + json(info) + ", " + json(values) + ", " + (bridged ? "true" : "false") + ");\n"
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

    static func json(_ value: Any) -> String {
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

    /// The start of every page script; the script's data comes in as
    /// `meta`, `saved` and `bridged`.
    static let prelude = #"""
    (function (meta, saved, bridged) {
      var own = Object.prototype.hasOwnProperty;
      function has(table, key) { return own.call(table, key); }
      var address = String(location.href).split('#')[0];
      function hit(rule) {
        try { return new RegExp(rule[0], rule[1] ? 'i' : '').test(address); } catch (e) { return false; }
      }
      if (!meta.include.some(hit) || meta.exclude.some(hit)) return;
      var flag = '__zbUserScript_' + meta.key;
      if (window[flag]) return;
      try { Object.defineProperty(window, flag, { value: true }); } catch (e) {}

      var handler = bridged && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.zbUserScript;
      function send(body) {
        if (!handler) return Promise.reject(new Error('Not available to scripts with @grant none'));
        return handler.postMessage(body);
      }
      function quiet(promise) { promise.catch(function () {}); }

      // No inherited keys: "toString" or "__proto__" are values like any other.
      var store = Object.create(null);
      Object.keys(saved || {}).forEach(function (key) { store[key] = saved[key]; });
      var resources = Object.create(null);
      Object.keys(meta.resources || {}).forEach(function (key) { resources[key] = meta.resources[key]; });
      function parse(text, fallback) {
        if (text === undefined || text === null) return fallback;
        try { return JSON.parse(text); } catch (e) { return fallback; }
      }
      var listeners = Object.create(null), nextListener = 0;
      function changed(key, oldText, newText) {
        Object.keys(listeners).forEach(function (id) {
          var listener = listeners[id];
          if (listener && listener.key === key) {
            try { listener.fn(key, parse(oldText), parse(newText), false); } catch (e) { console.error(e); }
          }
        });
      }
      function GM_getValue(key, fallback) {
        key = String(key);
        return has(store, key) ? parse(store[key], fallback) : fallback;
      }
      function GM_setValue(key, value) {
        key = String(key);
        var text = JSON.stringify(value);
        if (text === undefined) { GM_deleteValue(key); return; }
        var old = has(store, key) ? store[key] : undefined;
        store[key] = text;
        quiet(send({ op: 'set', key: key, value: text }));
        if (old !== text) changed(key, old, text);
      }
      function GM_deleteValue(key) {
        key = String(key);
        var old = has(store, key) ? store[key] : undefined;
        delete store[key];
        quiet(send({ op: 'set', key: key, value: null }));
        if (old !== undefined) changed(key, old, undefined);
      }
      function GM_listValues() { return Object.keys(store); }
      function GM_getValues(keys) {
        var out = {};
        if (Array.isArray(keys)) {
          keys.forEach(function (key) { if (has(store, key)) out[key] = parse(store[key]); });
        } else {
          Object.keys(keys || {}).forEach(function (key) { out[key] = has(store, key) ? parse(store[key]) : keys[key]; });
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
      var commands = Object.create(null), nextCommand = 0;
      function GM_registerMenuCommand(name, fn) {
        var id = ++nextCommand;
        commands[id] = { name: String(name), fn: fn };
        return id;
      }
      function GM_unregisterMenuCommand(id) { delete commands[id]; }
      function GM_getResourceText(name) {
        name = String(name);
        return has(resources, name) ? resources[name] : null;
      }
      function GM_getResourceURL(name) {
        var text = GM_getResourceText(name);
        if (text === null) return null;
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
      var nextRequest = 0;
      function GM_xmlhttpRequest(details) {
        details = details || {};
        var aborted = false;
        var id = meta.key + '-' + (++nextRequest);
        var type = details.responseType || '';
        var url;
        try { url = new URL(details.url, location.href).href; } catch (e) { url = String(details.url); }
        function call(name, value) {
          if (typeof details[name] === 'function') {
            try { details[name].call(details, value); } catch (e) { console.error('[' + meta.name + ']', e); }
          }
        }
        var promise = body(details.data).then(function (payload) {
          if (aborted) return { error: 'abort' };
          return send({
            op: 'xhr', id: id, method: String(details.method || 'GET').toUpperCase(), url: url,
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
          abort: function () {
            if (aborted) return;
            aborted = true;
            quiet(send({ op: 'abort', id: id }));
            call('onabort', {});
          },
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
/// serves, so a message can't speak for another one, and it only answers
/// what that script's `@grant` lines ask for.
final class UserScriptBridge: NSObject, WKScriptMessageHandlerWithReply {
    let scriptID: UUID
    private weak var model: MiniBrowserModel?
    /// Requests under way, by the page script's id, so `abort()` stops them.
    @MainActor private var transfers: [String: UserScriptTransfer] = [:]

    /// The `@grant` names that allow each call.
    static let grantsByOperation: [String: Set<String>] = [
        "set": [
            "GM_setValue", "GM_deleteValue", "GM_setValues", "GM_deleteValues",
            "GM.setValue", "GM.deleteValue", "GM.setValues", "GM.deleteValues",
        ],
        "open": ["GM_openInTab", "GM.openInTab"],
        "clipboard": ["GM_setClipboard", "GM.setClipboard"],
        "notify": ["GM_notification", "GM.notification"],
        "xhr": ["GM_xmlhttpRequest", "GM.xmlHttpRequest", "GM.xmlhttpRequest"],
        "abort": ["GM_xmlhttpRequest", "GM.xmlHttpRequest", "GM.xmlhttpRequest"],
    ]

    /// Whether a script with [metadata] may make the call [operation].
    static func allows(_ operation: String, for metadata: UserScriptMetadata) -> Bool {
        guard let grants = grantsByOperation[operation] else { return false }
        return metadata.hasGrant(grants)
    }

    /// Biggest value a script may keep under one key, and in all.
    static let maxValueBytes = 2 * 1024 * 1024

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
        guard message.world.name == worldName, let body = message.body as? [String: Any],
              let operation = body["op"] as? String
        else {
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
            guard Self.allows(operation, for: script.metadata) else {
                replyHandler(nil, "Not in this script\u{2019}s @grant list")
                return
            }
            let isPrivate = model?.isPrivate ?? false
            switch operation {
            case "set":
                guard let key = body["key"] as? String else { replyHandler(nil, nil); return }
                let value = body["value"] as? String
                if let value, value.utf8.count > Self.maxValueBytes {
                    replyHandler(nil, "The value is too big")
                    return
                }
                guard store.setValue(value, forKey: key, script: scriptID, isPrivate: isPrivate) else {
                    replyHandler(nil, "This script has saved too much")
                    return
                }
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
                notify(body, script: script, reply: replyHandler)
            case "xhr":
                request(body, script: script, pageURL: pageURL, reply: replyHandler)
            case "abort":
                if let id = body["id"] as? String { transfers.removeValue(forKey: id)?.cancel() }
                replyHandler(true, nil)
            default:
                replyHandler(nil, "Unknown call")
            }
        }
    }

    @MainActor
    private func notify(_ body: [String: Any], script: UserScript, reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let text = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (body["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = String([title, text].filter { !$0.isEmpty }.joined(separator: ": ").prefix(200))
        guard let model, !shown.isEmpty else { reply(false, nil); return }
        let line = "\(script.metadata.displayName(language: AppLanguage.current)) · \(shown)"
        if body["action"] as? Bool == true {
            var answered = false
            model.showNotice(
                line, symbol: "curlybraces", actionTitle: String(localized: "Open"),
                action: { answered = true; reply(true, nil) },
                onIgnore: { if !answered { reply(false, nil) } }
            )
        } else {
            model.showNotice(line, symbol: "curlybraces")
            reply(false, nil)
        }
    }

    /// `GM_xmlhttpRequest`: made by the app, so the page's own rules about
    /// other sites don't apply, through the Browser VPN while it's on. No
    /// cookies go with it or come back. Every redirect is checked against
    /// the same rules as the first address, and the answer stops at
    /// `UserScriptNetwork.maxResponseBytes`.
    @MainActor
    private func request(
        _ body: [String: Any], script: UserScript, pageURL: URL?,
        reply: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        let connects = script.metadata.connects
        let pageHost = pageURL?.host?.lowercased()
        let allows: @Sendable (URL) -> Bool = { url in
            guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let host = url.host
            else { return false }
            return UserScriptNetwork.mayConnect(to: host, connects: connects, pageHost: pageHost)
        }
        guard let text = body["url"] as? String, let url = URL(string: text), url.host != nil,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { reply(["error": "Only web addresses can be requested"], nil); return }
        guard allows(url) else {
            reply(["error": "\(url.host ?? "") isn\u{2019}t allowed by this script\u{2019}s @connect list"], nil)
            return
        }
        let method = (body["method"] as? String ?? "GET").uppercased()
        guard UserScriptNetwork.allowedMethods.contains(method) else {
            reply(["error": "The method \(method) isn\u{2019}t allowed"], nil)
            return
        }
        guard let configuration = BrowserVPN.shared.userScriptConfiguration() else {
            reply(["error": "The Browser VPN isn\u{2019}t connected"], nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let timeout = (body["timeout"] as? Double ?? 0) / 1000
        request.timeoutInterval = timeout > 0 ? min(timeout, 300) : 30
        for (name, value) in body["headers"] as? [String: Any] ?? [:] {
            let field = name.trimmingCharacters(in: .whitespaces)
            let lowered = field.lowercased()
            let text = "\(value)"
            guard !field.isEmpty,
                  !UserScriptNetwork.forbiddenHeaders.contains(lowered),
                  !lowered.hasPrefix("proxy-"), !lowered.hasPrefix("sec-"),
                  field.rangeOfCharacter(from: .newlines) == nil, !field.contains(":"),
                  text.rangeOfCharacter(from: .newlines) == nil
            else { continue }
            request.setValue(text, forHTTPHeaderField: field)
        }
        if let payload = body["body"] as? [String: Any] {
            if let text = payload["text"] as? String {
                request.httpBody = Data(text.utf8)
            } else if let base64 = payload["base64"] as? String {
                request.httpBody = Data(base64Encoded: base64)
            }
            if let type = payload["type"] as? String, request.value(forHTTPHeaderField: "Content-Type") == nil,
               type.rangeOfCharacter(from: .newlines) == nil {
                request.setValue(type, forHTTPHeaderField: "Content-Type")
            }
        }
        let binary = body["binary"] as? Bool ?? false
        let id = body["id"] as? String ?? UUID().uuidString
        let transfer = UserScriptTransfer(maxBytes: UserScriptNetwork.maxResponseBytes, allows: allows)
        transfers[id] = transfer
        Task { [weak self] in
            defer { self?.transfers.removeValue(forKey: id) }
            do {
                let (data, response) = try await transfer.run(request, configuration: configuration)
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
                    result["text"] = Self.text(data, encodingName: response.textEncodingName)
                }
                reply(result, nil)
            } catch let error as URLError where error.code == .timedOut {
                reply(["error": "timeout"], nil)
            } catch let error as URLError where error.code == .cancelled {
                reply(["error": "abort"], nil)
            } catch {
                reply(["error": error.localizedDescription], nil)
            }
        }
    }

    /// [data] as text, in the charset the response names when it is one
    /// the system knows, or else UTF-8.
    static func text(_ data: Data, encodingName: String?) -> String {
        if let encodingName {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(encodingName as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
                if let text = String(data: data, encoding: encoding) { return text }
            }
        }
        return String(decoding: data, as: UTF8.self)
    }
}
