import QuickLook
import SwiftUI
import UIKit

/// Every download since the app started: the ones still arriving (progress,
/// cancel) and the ones that are done (open, share, show in Files). The list
/// lives in memory only; the files stay where they were saved.
struct DownloadsPanel: View {
    @Environment(\.dismiss) private var dismiss
    @State private var downloads = BrowserDownloads.shared
    @State private var folder = BrowserDownloadFolder.shared
    @State private var preview: URL?
    /// Saved files outside the app's folder, opened while the panel is up so
    /// Open and Share can read them.
    @State private var opened: [URL] = []

    private var tasks: [BrowserDownloadTask] { downloads.tasks.reversed() }

    var body: some View {
        NavigationStack {
            Group {
                if tasks.isEmpty {
                    empty
                } else {
                    List {
                        Section {
                            ForEach(tasks) { task in
                                row(task)
                            }
                        } footer: {
                            Text(verbatim: "This list empties when Z-Browser quits. The files stay where they were saved.")
                        }
                    }
                }
            }
            .navigationTitle(Text(verbatim: "Downloads"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Text(verbatim: "Done") }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button { downloads.clearFinished() } label: { Text(verbatim: "Clear") }
                        .disabled(!tasks.contains { !$0.isActive })
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text(verbatim: "Saving to: \(saveToText)  \u{00B7}  Change in Settings \u{203A} Downloads")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
        .quickLookPreview($preview)
        .onAppear(perform: openScopes)
        .onChange(of: downloads.tasks.compactMap(\.scopeURL)) { _, _ in openScopes() }
        .onDisappear(perform: closeScopes)
    }

    private var saveToText: String {
        switch folder.choice {
        case .appFolder: "\(BrowserDownloadFolder.appFolderName)\u{2019}s folder"
        case .picked: folder.pickedName ?? "your folder"
        case .ask: "ask every time"
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text(verbatim: "No downloads yet")
                .font(.headline)
            Text(verbatim: "Files you download show here until Z-Browser quits.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func row(_ task: BrowserDownloadTask) -> some View {
        let canOpen = task.stage == .saved && task.fileURL != nil
        Button {
            if canOpen { preview = task.fileURL }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: Self.symbol(for: task.fileName))
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: task.fileName)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    detail(task)
                }
                Spacer(minLength: 4)
                if canOpen, let url = task.fileURL {
                    Button {
                        Self.showInFiles(url)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 18))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(verbatim: "Show in Files"))
                }
                if task.stage == .fetching {
                    Button {
                        downloads.cancel(taskIDs: [task.id])
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("browser.download.cancel"))
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if canOpen, let url = task.fileURL {
                Button { preview = url } label: { Label { Text(verbatim: "Open") } icon: { Image(systemName: "eye") } }
                SwiftUI.ShareLink(item: url) { Label { Text(verbatim: "Share") } icon: { Image(systemName: "square.and.arrow.up") } }
                Button { Self.showInFiles(url) } label: { Label { Text(verbatim: "Show in Files") } icon: { Image(systemName: "folder") } }
            }
            if !task.isActive {
                Button(role: .destructive) { downloads.removeFromList(task.id) } label: {
                    Label { Text(verbatim: "Remove from list") } icon: { Image(systemName: "minus.circle") }
                }
            }
        }
        .swipeActions(edge: .trailing) {
            if !task.isActive {
                Button(role: .destructive) { downloads.removeFromList(task.id) } label: {
                    Label { Text(verbatim: "Remove") } icon: { Image(systemName: "minus.circle") }
                }
            }
        }
        .swipeActions(edge: .leading) {
            if canOpen, let url = task.fileURL {
                SwiftUI.ShareLink(item: url) { Label { Text(verbatim: "Share") } icon: { Image(systemName: "square.and.arrow.up") } }
                    .tint(.blue)
            }
        }
    }

    @ViewBuilder
    private func detail(_ task: BrowserDownloadTask) -> some View {
        switch task.stage {
        case .fetching:
            HStack(spacing: 8) {
                if let fraction = task.fraction {
                    ProgressView(value: fraction)
                        .frame(maxWidth: 140)
                    Text(BrowserDownloadCapsule.percentLabel(fraction))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    ProgressView().controlSize(.mini)
                    Text(verbatim: Self.size(task.bytesReceived))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        case .choosingFolder:
            Text(verbatim: "Waiting for a folder\u{2026}")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .saved:
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: [task.totalBytes > 0 ? Self.size(task.totalBytes) : nil,
                                task.folderName.map { "in \($0)" }]
                    .compactMap { $0 }.joined(separator: " \u{00B7} "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let note = task.note {
                    Text(verbatim: note)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        case .failed(let reason):
            Text(verbatim: reason ?? "Failed")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    // MARK: - Files

    private func openScopes() {
        for url in downloads.tasks.compactMap(\.scopeURL) where !opened.contains(url) {
            if url.startAccessingSecurityScopedResource() { opened.append(url) }
        }
    }

    private func closeScopes() {
        for url in opened { url.stopAccessingSecurityScopedResource() }
        opened = []
    }

    /// Files, open at the folder that holds the file.
    static func showInFiles(_ file: URL) {
        let folder = file.deletingLastPathComponent().path
        let path = folder.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folder
        if let url = URL(string: "shareddocuments://" + path) {
            UIApplication.shared.open(url)
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func symbol(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "pdf": "doc.richtext"
        case "jpg", "jpeg", "png", "gif", "heic", "webp": "photo"
        case "mp4", "mov", "m4v", "webm": "film"
        case "mp3", "m4a", "wav", "aac", "flac": "music.note"
        case "zip", "rar", "7z", "gz", "tar": "doc.zipper"
        case "txt", "md", "rtf": "doc.text"
        case "conf": "lock.shield"
        default: "doc"
        }
    }
}
