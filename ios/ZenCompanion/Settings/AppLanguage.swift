import Foundation
import SwiftUI

/// The languages Z-Browser is translated into, and the reader's choice among
/// them (Settings › Language).
///
/// The choice is iOS's own per-app language: the app's `AppleLanguages`
/// preference, the same one Settings › Z-Browser › Language writes. Either
/// place shows and changes the same value, and iOS applies it the next time
/// the app opens. Kept in step with `scripts/localization/languages.py`.
enum AppLanguage {
    /// Xcode language codes, English first (the source language).
    static let codes = ["en", "de", "es", "fr", "it", "pt-BR", "ru", "zh-Hans"]

    private static let key = "AppleLanguages"

    /// The language chosen for Z-Browser, or nil when it follows the
    /// iPhone's languages.
    static var chosen: String? {
        guard let domain = Bundle.main.bundleIdentifier,
              let list = UserDefaults.standard.persistentDomain(forName: domain)?[key] as? [String],
              let first = list.first
        else { return nil }
        return supported(first)
    }

    /// The language the app shows now.
    static var current: String {
        supported(Bundle.main.preferredLocalizations.first ?? "en") ?? "en"
    }

    /// The language the app will show next time it opens.
    static var upcoming: String {
        if let chosen { return chosen }
        let preferred = Bundle.preferredLocalizations(from: codes, forPreferences: Locale.preferredLanguages)
        return supported(preferred.first ?? "en") ?? "en"
    }

    /// Sets the language for the next launch; nil follows the iPhone again.
    static func choose(_ code: String?) {
        if let code {
            UserDefaults.standard.set([code], forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// The supported code for an `AppleLanguages` entry such as `it-IT`,
    /// `pt-PT` or `zh-Hans-CN`.
    static func supported(_ identifier: String) -> String? {
        if codes.contains(identifier) { return identifier }
        let language = Locale.Language(identifier: identifier)
        guard let base = language.languageCode?.identifier else { return nil }
        switch base {
        case "pt": return "pt-BR"
        // Traditional Chinese readers get Simplified rather than English.
        case "zh": return "zh-Hans"
        default: return codes.contains(base) ? base : nil
        }
    }

    /// The language's name in the language the app shows now ("Italian").
    static func name(_ code: String) -> String {
        Locale(identifier: current).localizedString(forIdentifier: code)?.capitalized(with: Locale(identifier: current))
            ?? code
    }

    /// The language's name in itself ("Italiano").
    static func nativeName(_ code: String) -> String {
        Locale(identifier: code).localizedString(forIdentifier: code)?.capitalized(with: Locale(identifier: code))
            ?? code
    }

    /// Every language, in alphabetical order of its name as shown now.
    static var sorted: [String] {
        codes.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }
}

/// Settings › Language: one menu with the iPhone's language first, then every
/// language in alphabetical order, each also named in itself.
struct LanguageSettingsSection: View {
    let scheme: ColorScheme
    /// What the menu shows as picked: the stored choice, re-read when the
    /// settings open, so a change made in iOS Settings shows here too.
    @State private var chosen: String? = AppLanguage.chosen

    var body: some View {
        SettingsSection(title: "Language", scheme: scheme) {
            VStack(alignment: .leading, spacing: 6) {
                SettingsRow(title: "App language", systemImage: "globe", scheme: scheme) {
                    Menu {
                        Button {
                            pick(nil)
                        } label: {
                            if chosen == nil {
                                Label("Same as iPhone", systemImage: "checkmark")
                            } else {
                                Text("Same as iPhone")
                            }
                        }
                        Divider()
                        ForEach(AppLanguage.sorted, id: \.self) { code in
                            Button {
                                pick(code)
                            } label: {
                                if chosen == code {
                                    Label(AppLanguage.name(code), systemImage: "checkmark")
                                } else {
                                    Text(AppLanguage.name(code))
                                }
                                if AppLanguage.nativeName(code) != AppLanguage.name(code) {
                                    Text(AppLanguage.nativeName(code))
                                }
                            }
                        }
                    } label: {
                        SettingsMenuValue(text: valueText, scheme: scheme)
                    }
                }
                .liftCard(scheme)

                if AppLanguage.upcoming != AppLanguage.current {
                    Text("Z-Browser switches to \(AppLanguage.name(AppLanguage.upcoming)) the next time it opens. Close it from the app switcher and open it again.")
                        .zenFont(12, design: .rounded)
                        .foregroundStyle(Palette.ink(scheme).opacity(0.5))
                        .padding(.horizontal, 4)
                }
            }
        }
        .onAppear { chosen = AppLanguage.chosen }
    }

    private var valueText: String {
        guard let chosen else { return String(localized: "Same as iPhone") }
        return AppLanguage.name(chosen)
    }

    private func pick(_ code: String?) {
        AppLanguage.choose(code)
        chosen = AppLanguage.chosen
    }
}
