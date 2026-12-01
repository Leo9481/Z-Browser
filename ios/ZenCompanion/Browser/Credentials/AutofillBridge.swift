import Foundation
import WebKit

/// Filling sign-in forms and address forms from Z-Browser's own store.
///
/// The script runs in a world of its own, apart from the page's scripts: the
/// page can't read it or post to its handler, so it can't ask for a fill or
/// pretend a form was sent. It reports which kind of field has the focus and
/// what a sign-in form sent; the browser answers with a suggestion in the
/// keyboard bar, and fills only after the reader taps it.
enum AutofillBridge {
    static let handlerName = "zbAutofill"
    static let world = WKContentWorld.world(name: "zbAutofill")

    static func addScript(to controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: world
        ))
    }

    static let script = #"""
    (function () {
      if (window.__zbAutofill) return;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.zbAutofill;
      if (!handler) return;
      window.__zbAutofill = true;

      var TOKENS = {
        'name': 'name', 'given-name': 'given', 'family-name': 'family', 'email': 'email',
        'tel': 'tel', 'tel-national': 'tel', 'organization': 'organization',
        'street-address': 'street', 'address-line1': 'line1', 'address-line2': 'line2',
        'address-level1': 'region', 'address-level2': 'city', 'postal-code': 'postal',
        'country': 'country', 'country-name': 'country'
      };
      var PATTERNS = [
        ['email', /e-?mail/],
        ['tel', /phone|mobile|handy|cellul|telefon|\btel\b/],
        ['postal', /zip|postal|post.?code|\bplz\b|\bcap\b|cod.?post|eircode/],
        ['city', /city|town|\bort\b|stadt|citt|ville|ciudad|localit|suburb/],
        ['region', /state|province|region|county|bundesland|provincia|prefecture/],
        ['country', /country|\bland\b|paese|nazione|\bpays\b|pa[ií]s/],
        ['line2', /address.?(line)?.?2|apartment|\bapt\b|suite|\bunit\b|interno|zusatz/],
        ['line1', /address|street|stra(ss|ß)e|indirizzo|\bvia\b|adresse|direcci/],
        ['organization', /company|organi[sz]ation|firma|azienda|business/],
        ['given', /first.?name|given|fname|vorname|\bnome\b|pr[eé]nom/],
        ['family', /last.?name|surname|family|lname|nachname|cognome|\bnom\b/],
        ['name', /full.?name|your.?name|^name$|\bname\b/]
      ];
      var TEXT_TYPES = ['', 'text', 'email', 'tel'];

      function visible(field) {
        if (field.disabled || field.readOnly || field.type === 'hidden') return false;
        var rect = field.getBoundingClientRect();
        return rect.width > 0 && rect.height > 0;
      }
      function tokens(field) {
        return (field.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/).filter(Boolean);
      }
      function describe(field) {
        var label = field.labels && field.labels.length ? field.labels[0].textContent : '';
        return [field.name, field.id, field.placeholder, field.getAttribute('aria-label'), label]
          .join(' ').toLowerCase();
      }
      function isTextInput(field) {
        return field.tagName === 'INPUT' && TEXT_TYPES.indexOf((field.getAttribute('type') || '').toLowerCase()) >= 0;
      }
      function scope(field) {
        return (field && field.form) || document;
      }
      function passwords(root) {
        return Array.prototype.filter.call(root.querySelectorAll('input[type=password]'), visible);
      }

      function loginKind(field) {
        if (!field || field.tagName !== 'INPUT') return null;
        if (field.type === 'password') {
          return tokens(field).indexOf('new-password') >= 0 ? null : 'password';
        }
        if (!isTextInput(field)) return null;
        var marks = tokens(field);
        if (marks.indexOf('username') >= 0) return 'username';
        var text = describe(field);
        if (/user.?name|login|identifier|benutzer|utente|account/.test(text)) return 'username';
        if ((field.type === 'email' || /e-?mail/.test(text)) && passwords(scope(field)).length) return 'username';
        return null;
      }

      function contactKind(field) {
        if (!field || !(isTextInput(field) || field.tagName === 'SELECT' || field.tagName === 'TEXTAREA')) return null;
        var marks = tokens(field);
        for (var i = 0; i < marks.length; i++) {
          if (/^(cc-|one-time-code|current-password|new-password|username)/.test(marks[i])) return null;
          if (TOKENS[marks[i]]) return TOKENS[marks[i]];
        }
        if (field.type === 'email') return 'email';
        if (field.type === 'tel') return 'tel';
        var text = describe(field);
        if (/search|captcha|coupon|promo|card|cvv|iban/.test(text)) return null;
        for (var j = 0; j < PATTERNS.length; j++) {
          if (PATTERNS[j][1].test(text)) return PATTERNS[j][0];
        }
        return null;
      }

      var lastUser = '';
      document.addEventListener('focusin', function (event) {
        var field = event.target;
        var login = loginKind(field);
        handler.postMessage({ op: 'focus', login: login, contact: login ? null : contactKind(field) });
      }, true);
      document.addEventListener('focusout', function () {
        handler.postMessage({ op: 'focus', login: null, contact: null });
      }, true);
      document.addEventListener('input', function (event) {
        if (loginKind(event.target) === 'username') lastUser = event.target.value || '';
      }, true);

      // What a sign-in form sends, once per username and password.
      var lastSent = '';
      function capture(root) {
        var fields = passwords(root).filter(function (field) { return field.value; });
        if (!fields.length) return;
        var fresh = fields.filter(function (field) { return tokens(field).indexOf('new-password') >= 0; });
        var password;
        if (fresh.length) password = fresh[0].value;
        else if (fields.length >= 3) password = fields[1].value;
        else if (fields.length === 2) password = fields[1].value;
        else password = fields[0].value;
        var username = '';
        var candidates = Array.prototype.filter.call(root.querySelectorAll('input'), function (field) {
          return isTextInput(field) && field.value && (visible(field) || tokens(field).indexOf('username') >= 0);
        });
        var marked = candidates.filter(function (field) { return tokens(field).indexOf('username') >= 0; });
        if (marked.length) {
          username = marked[0].value;
        } else {
          var first = fields[0];
          var before = candidates.filter(function (field) {
            return field.compareDocumentPosition(first) & Node.DOCUMENT_POSITION_FOLLOWING;
          });
          username = before.length ? before[before.length - 1].value : lastUser;
        }
        var key = username + '\n' + password;
        if (key === lastSent) return;
        lastSent = key;
        handler.postMessage({ op: 'submit', username: String(username).trim(), password: password });
      }
      document.addEventListener('submit', function (event) { capture(event.target); }, true);
      document.addEventListener('click', function (event) {
        var target = event.target && event.target.closest &&
          event.target.closest('button, input[type=submit], input[type=button], [role=button]');
        if (target) capture(scope(target));
      }, true);
      document.addEventListener('keydown', function (event) {
        if (event.key === 'Enter' && event.target && event.target.type === 'password') capture(scope(event.target));
      }, true);

      var setValue = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
      var setAreaValue = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set;
      function put(field, value) {
        if (field.tagName === 'SELECT') {
          var wanted = [].concat(value).map(function (v) { return String(v).toLowerCase(); });
          for (var i = 0; i < field.options.length; i++) {
            var option = field.options[i];
            if (wanted.indexOf(option.value.toLowerCase()) >= 0 || wanted.indexOf(option.text.trim().toLowerCase()) >= 0) {
              field.selectedIndex = i;
              field.dispatchEvent(new Event('change', { bubbles: true }));
              return true;
            }
          }
          return false;
        }
        var text = Array.isArray(value) ? value[value.length > 1 ? 1 : 0] : String(value);
        if (field.tagName === 'TEXTAREA') setAreaValue.call(field, text); else setValue.call(field, text);
        field.dispatchEvent(new Event('input', { bubbles: true }));
        field.dispatchEvent(new Event('change', { bubbles: true }));
        return true;
      }

      window.__zbFill = function (data) {
        var active = document.activeElement;
        var root = scope(active);
        var filled = 0;
        if (data.login) {
          var fields = Array.prototype.filter.call(root.querySelectorAll('input'), visible);
          fields.forEach(function (field) {
            var kind = loginKind(field);
            if (kind === 'password' && put(field, data.login.password)) filled++;
            if (kind === 'username' && data.login.username && put(field, data.login.username)) filled++;
          });
        }
        if (data.contact) {
          var all = Array.prototype.filter.call(root.querySelectorAll('input, select, textarea'), visible);
          all.forEach(function (field) {
            var kind = contactKind(field);
            if (!kind || data.contact[kind] == null) return;
            if (field !== active && field.tagName !== 'SELECT' && field.value) return;
            if (put(field, data.contact[kind])) filled++;
          });
        }
        return filled;
      };
    })();
    """#

    /// Holds the tab's autofill; that holds the tab weakly.
    final class Handler: NSObject, WKScriptMessageHandler {
        private let autofill: PageAutofill

        init(autofill: PageAutofill) {
            self.autofill = autofill
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            let origin = message.frameInfo.securityOrigin
            let scheme = origin.protocol
            let host = origin.host
            MainActor.assumeIsolated {
                switch body["op"] as? String {
                case "focus":
                    autofill.focusChanged(
                        login: body["login"] as? String,
                        contact: body["contact"] as? String,
                        host: host
                    )
                case "submit":
                    autofill.formSent(
                        username: String((body["username"] as? String ?? "").prefix(256)),
                        password: String((body["password"] as? String ?? "").prefix(1_024)),
                        scheme: scheme,
                        host: host
                    )
                default:
                    break
                }
            }
        }
    }
}

/// What the keyboard bar offers to fill. One option fills on tap; more
/// open a menu.
struct FillSuggestion {
    struct Option {
        let title: String
        let action: () -> Void
    }

    let title: String
    let systemImage: String
    let options: [Option]
}

/// One tab's side of autofill: suggestions in its keyboard bar, saving what
/// its sign-in forms send, and the fills themselves.
@MainActor
final class PageAutofill {
    private weak var model: MiniBrowserModel?
    private var clearTask: Task<Void, Never>?

    init(model: MiniBrowserModel) {
        self.model = model
    }

    private var webView: MiniBrowserWebView? { model?.webView as? MiniBrowserWebView }

    /// The host on screen now; a fill for another site is dropped.
    private var currentHost: String? { model?.webView?.url?.host?.lowercased() }

    func focusChanged(login: String?, contact: String?, host: String) {
        clearTask?.cancel()
        let suggestion = suggestion(login: login, contact: contact, host: host)
        if suggestion == nil {
            // Focus moving between two fields reports a blur first: wait a
            // moment so the bar doesn't flicker.
            clearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                self?.webView?.fillSuggestion = nil
            }
        } else {
            webView?.fillSuggestion = suggestion
        }
    }

    private func suggestion(login: String?, contact: String?, host: String) -> FillSuggestion? {
        if login != nil, CredentialSettings.shared.loginsEnabled {
            let logins = LoginStore.shared.logins(forHost: host)
            guard !logins.isEmpty else { return nil }
            let title = logins.count == 1
                ? logins[0].displayName
                : String(localized: "\(logins.count) saved passwords")
            return FillSuggestion(
                title: title,
                systemImage: "key.fill",
                options: logins.map { saved in
                    FillSuggestion.Option(title: saved.displayName) { [weak self] in
                        Task { await self?.fill(saved, host: host) }
                    }
                }
            )
        }
        if contact != nil {
            let info = ContactInfoStore.shared.info
            guard !info.isEmpty else { return nil }
            return FillSuggestion(
                title: String(localized: "Fill contact info"),
                systemImage: "person.text.rectangle",
                options: [FillSuggestion.Option(title: info.fullName) { [weak self] in
                    Task { await self?.fillContact(host: host) }
                }]
            )
        }
        return nil
    }

    // MARK: Filling

    private func fill(_ login: SavedLogin, host: String) async {
        guard let site = BrowsingData.site(of: host), let current = currentHost,
              BrowsingData.host(current, isIn: site), BrowsingData.host(login.host, isIn: site) else { return }
        guard await DeviceOwner.confirm(String(localized: "Fill your password for \(login.site)")) != nil,
              currentHost == current,
              let password = LoginStore.shared.password(for: login) else { return }
        await run(["login": ["username": login.username, "password": password]])
    }

    private func fillContact(host: String) async {
        guard currentHost == host.lowercased() else { return }
        if CredentialSettings.shared.contactLocked {
            guard await DeviceOwner.confirm(String(localized: "Fill your contact info")) != nil,
                  currentHost == host.lowercased() else { return }
        }
        await run(["contact": ContactInfoStore.shared.info.fillValues()])
    }

    private func run(_ data: [String: Any]) async {
        _ = try? await webView?.callAsyncJavaScript(
            "return window.__zbFill ? window.__zbFill(data) : 0;",
            arguments: ["data": data],
            in: nil,
            contentWorld: AutofillBridge.world
        )
    }

    // MARK: Saving

    func formSent(username: String, password: String, scheme: String, host: String) {
        guard CredentialSettings.shared.loginsEnabled,
              let model, !model.isPrivate,
              scheme.lowercased() == "https", !password.isEmpty,
              DeviceOwner.hasPasscode else { return }
        let store = LoginStore.shared
        let host = host.lowercased()
        let offer = LoginStore.offer(username: username, password: password, known: store.knownPasswords(host: host))
        let site = BrowsingData.site(of: host) ?? host
        switch offer {
        case .none:
            return
        case .save:
            model.showNotice(
                String(localized: "Save password for \(site)?"),
                symbol: "key.fill",
                actionTitle: String(localized: "Save")
            ) { [weak model] in
                store.save(host: host, username: username, password: password)
                model?.showNotice(String(localized: "Password saved"), symbol: "checkmark")
            }
        case .update:
            let name = username.isEmpty ? site : username
            model.showNotice(
                String(localized: "Update the password for \(name)?"),
                symbol: "key.fill",
                actionTitle: String(localized: "Update")
            ) { [weak model] in
                store.save(host: host, username: username, password: password)
                model?.showNotice(String(localized: "Password updated"), symbol: "checkmark")
            }
        }
    }
}
