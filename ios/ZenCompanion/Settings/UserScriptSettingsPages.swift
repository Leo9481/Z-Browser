import SwiftUI
import UniformTypeIdentifiers

/// Settings › Userscripts: the installed scripts with a switch each, and
/// ways to add more (a link, a file) or update them.
struct UserScriptSettingsPage: View {
    let scheme: ColorScheme

    private let store = UserScriptStore.shared
    @State private var link = ""
    @State private var working = false
    @State private var message: String?
    @State private var importing = false

    var body: some View {
        SettingsSubpage(title: "Userscripts", scheme: scheme) {
            SettingsSection(title: "Installed", scheme: scheme) {
                if store.scripts.isEmpty {
                    Text("No userscripts yet. Open a script\u{2019}s page on greasyfork.org and tap Install, or add one below.")
                        .zenFont(14, design: .rounded)
                        .foregroundStyle(Palette.ink(scheme).opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .liftCard(scheme)
                } else {
                    VStack(spacing: 0) {
                        ForEach(store.scripts) { script in
                            if script.id != store.scripts.first?.id {
                                SettingsHairline(scheme: scheme)
                            }
                            UserScriptRow(script: script, scheme: scheme)
                        }
                    }
                    .liftCard(scheme)
                }
            }

            SettingsSection(title: "Add", scheme: scheme) {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "link")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Palette.ink(scheme).opacity(0.6))
                            .frame(width: 20)
                        TextField("Link to a .user.js file", text: $link)
                            .zenFont(16, design: .rounded)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.go)
                            .onSubmit(addFromLink)
                        Button("Add", action: addFromLink)
                            .zenFont(16, weight: .semibold, design: .rounded)
                            .foregroundStyle(Palette.coral(scheme))
                            .disabled(URL(string: link.trimmingCharacters(in: .whitespaces))?.host == nil || working)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 54)

                    SettingsHairline(scheme: scheme)

                    Button {
                        importing = true
                    } label: {
                        SettingsRow(title: "Import a file", systemImage: "doc.badge.plus", scheme: scheme) { EmptyView() }
                    }
                    .buttonStyle(PressedButtonStyle())

                    if !store.scripts.isEmpty {
                        SettingsHairline(scheme: scheme)
                        Button(action: updateAll) {
                            SettingsRow(title: "Check for updates", systemImage: "arrow.triangle.2.circlepath", scheme: scheme) {
                                if working { ProgressView() }
                            }
                        }
                        .buttonStyle(PressedButtonStyle())
                        .disabled(working)
                    }
                }
                .liftCard(scheme)
            }

            if let message {
                Text(verbatim: message)
                    .zenFont(14, design: .rounded)
                    .foregroundStyle(Palette.ink(scheme).opacity(0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("Userscripts are small programs that change how websites look and work, like in Tampermonkey. Only install scripts you trust: a script can read and change everything on the sites it runs on. Changes apply from the next page load.")
                .zenFont(13, design: .rounded)
                .foregroundStyle(Palette.ink(scheme).opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.javaScript, .plainText]) { result in
            guard case .success(let url) = result else { return }
            importFile(url)
        }
    }

    private func addFromLink() {
        let text = link.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text), url.host != nil, !working else { return }
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                let draft = try await UserScriptStore.draft(from: url)
                let script = try await store.install(draft)
                link = ""
                message = String(localized: "\u{201C}\(script.metadata.displayName(language: AppLanguage.current))\u{201D} installed.")
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func importFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), let source = String(data: data, encoding: .utf8) else {
            message = String(localized: "Couldn\u{2019}t read that file.")
            return
        }
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                let draft = try UserScriptStore.draft(source: source, url: nil)
                let script = try await store.install(draft)
                message = String(localized: "\u{201C}\(script.metadata.displayName(language: AppLanguage.current))\u{201D} installed.")
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func updateAll() {
        working = true
        message = nil
        Task {
            let count = await store.updateAll()
            working = false
            message = count == 0
                ? String(localized: "Every userscript is up to date.")
                : String(localized: "Updated \(count) userscripts.")
        }
    }
}

/// One script in the list: its name and version, its switch, and a way in
/// to its details.
private struct UserScriptRow: View {
    let script: UserScript
    let scheme: ColorScheme

    var body: some View {
        HStack(spacing: 12) {
            NavigationLink {
                UserScriptDetailPage(id: script.id, scheme: scheme)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "curlybraces")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Palette.ink(scheme).opacity(0.6))
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: script.metadata.displayName(language: AppLanguage.current))
                            .zenFont(16, weight: .medium, design: .rounded)
                            .foregroundStyle(Palette.ink(scheme))
                            .lineLimit(2)
                        if let version = script.metadata.version {
                            Text(verbatim: version)
                                .zenFont(12, design: .rounded)
                                .foregroundStyle(Palette.ink(scheme).opacity(0.5))
                        }
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressedButtonStyle())

            Toggle("Run this script", isOn: Binding(
                get: { UserScriptStore.shared.script(script.id)?.enabled ?? false },
                set: { UserScriptStore.shared.setEnabled($0, for: script.id) }
            ))
            .labelsHidden()
            .tint(Palette.coral(scheme))
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 62)
    }
}

/// One script: what it is, where it runs, what it may do, its code, and
/// its update and delete buttons.
private struct UserScriptDetailPage: View {
    let id: UUID
    let scheme: ColorScheme

    private let store = UserScriptStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false
    @State private var updating = false
    @State private var message: String?

    var body: some View {
        if let script = store.script(id) {
            content(script)
        } else {
            Color.clear.onAppear { dismiss() }
        }
    }

    private func content(_ script: UserScript) -> some View {
        let metadata = script.metadata
        let language = AppLanguage.current
        return SettingsSubpage(title: "Userscript", scheme: scheme) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: metadata.displayName(language: language))
                    .zenFont(20, weight: .semibold, design: .rounded)
                    .foregroundStyle(Palette.ink(scheme))
                let byline = [metadata.version.map { "v\($0)" }, metadata.author].compactMap { $0 }.joined(separator: " · ")
                if !byline.isEmpty {
                    Text(verbatim: byline)
                        .zenFont(13, design: .rounded)
                        .foregroundStyle(Palette.ink(scheme).opacity(0.55))
                }
                if let description = metadata.displayDescription(language: language) {
                    Text(verbatim: description)
                        .zenFont(14, design: .rounded)
                        .foregroundStyle(Palette.ink(scheme).opacity(0.75))
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 0) {
                SettingsToggleRow(
                    title: "Run this script",
                    systemImage: "power",
                    scheme: scheme,
                    isOn: Binding(
                        get: { store.script(id)?.enabled ?? false },
                        set: { store.setEnabled($0, for: id) }
                    )
                )
            }
            .liftCard(scheme)

            SettingsSection(title: "Runs on", scheme: scheme) {
                rulesCard(metadata.matches + metadata.includes, empty: String(localized: "Every website"))
            }
            if !metadata.excludes.isEmpty {
                SettingsSection(title: "Not on", scheme: scheme) {
                    rulesCard(metadata.excludes, empty: "")
                }
            }
            SettingsSection(title: "Permissions", scheme: scheme) {
                let grants = metadata.grants.filter { $0 != "none" }
                rulesCard(
                    grants + metadata.connects.map { "@connect \($0)" },
                    empty: String(localized: "None: it runs as part of the page")
                )
            }

            VStack(spacing: 0) {
                NavigationLink {
                    UserScriptCodePage(source: script.source, scheme: scheme)
                } label: {
                    SettingsRow(title: "Show code", systemImage: "chevron.left.forwardslash.chevron.right", scheme: scheme) {
                        SettingsChevron(scheme: scheme)
                    }
                }
                .buttonStyle(PressedButtonStyle())

                if metadata.updateSource != nil || script.installURL != nil {
                    SettingsHairline(scheme: scheme)
                    Button(action: update) {
                        SettingsRow(title: "Check for update", systemImage: "arrow.triangle.2.circlepath", scheme: scheme) {
                            if updating { ProgressView() }
                        }
                    }
                    .buttonStyle(PressedButtonStyle())
                    .disabled(updating)
                }

                SettingsHairline(scheme: scheme)
                Button {
                    confirmingDelete = true
                } label: {
                    SettingsRow(title: "Delete", systemImage: "trash", scheme: scheme, color: .red) { EmptyView() }
                }
                .buttonStyle(PressedButtonStyle())
            }
            .liftCard(scheme)

            if let message {
                Text(verbatim: message)
                    .zenFont(14, design: .rounded)
                    .foregroundStyle(Palette.ink(scheme).opacity(0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let source = script.installURL ?? metadata.homepage {
                Text(verbatim: source.absoluteString)
                    .zenFont(12, design: .rounded)
                    .foregroundStyle(Palette.ink(scheme).opacity(0.45))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .confirmationDialog(
            Text("Delete \u{201C}\(metadata.displayName(language: language))\u{201D}?"),
            isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { store.delete(id) }
        } message: {
            Text("The script and the values it saved are removed.")
        }
    }

    private func rulesCard(_ lines: [String], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if lines.isEmpty {
                Text(verbatim: empty)
                    .zenFont(14, design: .rounded)
                    .foregroundStyle(Palette.ink(scheme).opacity(0.7))
            } else {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Palette.ink(scheme).opacity(0.8))
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .liftCard(scheme)
    }

    private func update() {
        updating = true
        message = nil
        Task {
            defer { updating = false }
            do {
                message = try await store.update(id)
                    ? String(localized: "Updated to the latest version.")
                    : String(localized: "Already the latest version.")
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

/// A script's code, to read and copy.
private struct UserScriptCodePage: View {
    let source: String
    let scheme: ColorScheme

    var body: some View {
        ScrollView {
            Text(verbatim: source)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Palette.ink(scheme))
                .textSelection(.enabled)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Palette.background(scheme).ignoresSafeArea())
        .navigationTitle(Text("Code"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
