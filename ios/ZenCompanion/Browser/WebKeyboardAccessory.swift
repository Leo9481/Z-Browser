import UIKit
import WebKit

/// The floating bar above the keyboard while a page's own text field is
/// focused: arrows to move between the page's fields, a checkmark to finish.
///
/// iOS 26 draws its own glass behind an input accessory, but a plain toolbar
/// fills that area edge to edge. Safari's bar is inset and rounded, so the
/// content here is a capsule of its own, with air around it.
final class WebKeyboardAccessory: UIView {
    private weak var webView: WKWebView?
    /// Z-Browser's own fill suggestion (a saved password, contact info),
    /// between the arrows and the checkmark. Hidden when there is none.
    private let fillButton = UIButton(type: .system)

    init(webView: WKWebView) {
        self.webView = webView
        // An input accessory is laid out from its frame, not its intrinsic
        // size: a zero frame is a zero-height bar, which is the same as none.
        // The width follows the keyboard (flexible width), so the web view's
        // own width is only a starting value; no screen is asked, since a
        // two-display iPhone has no single main screen.
        super.init(frame: CGRect(x: 0, y: 0, width: webView.bounds.width, height: 56))
        backgroundColor = .clear
        autoresizingMask = [.flexibleWidth]

        let bar = UIVisualEffectView(effect: Self.barEffect())
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.layer.cornerRadius = 22
        bar.layer.cornerCurve = .continuous
        bar.clipsToBounds = true
        addSubview(bar)

        let previous = button(systemName: "chevron.up", label: "browser.field_previous", action: #selector(focusPreviousField))
        let next = button(systemName: "chevron.down", label: "browser.field_next", action: #selector(focusNextField))
        let done = button(systemName: "checkmark", label: "common.done", action: #selector(finishEditing))

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        configureFillButton()

        let stack = UIStackView(arrangedSubviews: [previous, next, fillButton, spacer, done])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(stack)

        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),

            stack.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: bar.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 56)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: 56)
    }

    private func configureFillButton() {
        var configuration = UIButton.Configuration.plain()
        configuration.imagePadding = 6
        configuration.baseForegroundColor = .label
        configuration.titleLineBreakMode = .byTruncatingMiddle
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
            return attributes
        }
        fillButton.configuration = configuration
        fillButton.isHidden = true
        fillButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fillButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
    }

    private static let fillActionID = UIAction.Identifier("zbrowser.fill")

    /// Shows [suggestion] in the bar, or hides the button for nil. One
    /// option fills on tap; several open a menu to pick from.
    func show(_ suggestion: FillSuggestion?) {
        guard let suggestion, !suggestion.options.isEmpty else {
            fillButton.isHidden = true
            fillButton.menu = nil
            return
        }
        fillButton.configuration?.title = suggestion.title
        fillButton.configuration?.image = UIImage(systemName: suggestion.systemImage)
        fillButton.accessibilityLabel = suggestion.title
        if suggestion.options.count == 1 {
            let option = suggestion.options[0]
            fillButton.menu = nil
            fillButton.showsMenuAsPrimaryAction = false
            // Same identifier: replaces the last suggestion's action.
            fillButton.addAction(UIAction(identifier: Self.fillActionID) { _ in option.action() }, for: .primaryActionTriggered)
        } else {
            fillButton.removeAction(identifiedBy: Self.fillActionID, for: .primaryActionTriggered)
            fillButton.menu = UIMenu(children: suggestion.options.map { option in
                UIAction(title: option.title, image: UIImage(systemName: "person.crop.circle")) { _ in option.action() }
            })
            fillButton.showsMenuAsPrimaryAction = true
        }
        fillButton.isHidden = false
    }

    /// Glass on iOS 26, the closest chrome material before it.
    private static func barEffect() -> UIVisualEffect {
        if #available(iOS 26.0, *) {
            return UIGlassEffect(style: .regular)
        }
        return UIBlurEffect(style: .systemChromeMaterial)
    }

    private func button(systemName: String, label: String, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: systemName), for: .normal)
        button.tintColor = .label
        button.accessibilityLabel = String(localized: String.LocalizationValue(label))
        button.addTarget(self, action: action, for: .touchUpInside)
        // 34pt reads like Safari's glyphs, 44pt is what a finger needs.
        button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        button.imageView?.contentMode = .scaleAspectFit
        button.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold),
            forImageIn: .normal
        )
        return button
    }

    @objc private func focusPreviousField() {
        move(by: -1)
    }

    @objc private func focusNextField() {
        move(by: 1)
    }

    @objc private func finishEditing() {
        webView?.endEditing(true)
        webView?.evaluateJavaScript(
            "document.activeElement && document.activeElement.blur()",
            completionHandler: nil
        )
    }

    /// Steps through the page's own fields. Browsers do not expose focus order
    /// to the app, so the page answers this one.
    private func move(by step: Int) {
        let script = """
        (function(step) {
          var fields = Array.prototype.slice.call(
            document.querySelectorAll('input, textarea, select, [contenteditable=""], [contenteditable="true"]')
          ).filter(function(field) {
            if (field.disabled || field.readOnly) return false;
            if (field.type === 'hidden') return false;
            var rect = field.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0;
          });
          var index = fields.indexOf(document.activeElement);
          if (index < 0) return;
          var target = fields[index + step];
          if (!target) return;
          target.focus();
          if (target.scrollIntoView) target.scrollIntoView({ block: 'nearest' });
        })(\(step));
        """
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }
}
