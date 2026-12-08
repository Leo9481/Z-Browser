import SwiftUI
import WebKit

/// The page's videos and streams (as FetchV lists them) and every file it
/// links to (as JDownloader's link grabber collects them), ready to download.
struct PageMediaSheet: View {
    let model: MiniBrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.media

    enum Tab: Hashable { case media, links }

    var body: some View {
        NavigationStack {
            Group {
                switch tab {
                case .media: PageMediaList(model: model, done: { dismiss() })
                case .links: PageLinkList(model: model, done: { dismiss() })
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker(selection: $tab) {
                        Text("Videos").tag(Tab.media)
                        Text("Links").tag(Tab.links)
                    } label: {
                        Text("Show")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 240)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Text("Done") }
                }
            }
        }
    }
}

// MARK: - Videos

private struct PageMediaList: View {
    let model: MiniBrowserModel
    let done: () -> Void

    var body: some View {
        if model.pageMedia.isEmpty {
            ContentUnavailableView {
                Label { Text("No videos found yet") } icon: { Image(systemName: "film.stack") }
            } description: {
                Text("Some videos only show up once they start playing. Play it, then come back here. A protected video can still be captured with Record screen in the menu.")
            }
        } else {
            List {
                Section {
                    ForEach(model.pageMedia) { media in
                        PageMediaRow(media: media, model: model, done: done)
                    }
                } footer: {
                    Text("Streams are saved as MP4. Videos protected with DRM can\u{2019}t be downloaded.")
                }
            }
        }
    }
}

private struct PageMediaRow: View {
    let media: DetectedMedia
    let model: MiniBrowserModel
    let done: () -> Void

    @State private var info: StreamInfo?
    @State private var loadFailed = false
    @State private var choice: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: DownloadManager.fileName(from: media.url))
                        .font(.body)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if info?.isLive == true {
                    Text("LIVE")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.red))
                }
            }
            actions
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button {
                UIPasteboard.general.url = media.url
            } label: {
                Label { Text("Copy link") } icon: { Image(systemName: "doc.on.doc") }
            }
        }
        .task(id: media.url) { await loadInfo() }
    }

    private var symbol: String {
        switch media.kind {
        case .hls, .dash: info?.isLive == true ? "dot.radiowaves.left.and.right" : "play.rectangle"
        case .video: "film"
        case .audio: "music.note"
        }
    }

    private var detail: String {
        var parts: [String] = []
        switch media.kind {
        case .hls: parts.append(info?.isLive == true ? String(localized: "Live stream") : String(localized: "Video stream"))
        case .dash: parts.append(String(localized: "DASH stream"))
        case .video: parts.append(String(localized: "Video file"))
        case .audio: parts.append(String(localized: "Audio file"))
        }
        if let info, !info.isLive, info.duration > 0 { parts.append(DownloadFormat.duration(info.duration)) }
        if let host = media.url.host { parts.append(host) }
        return parts.joined(separator: " \u{00B7} ")
    }

    @ViewBuilder
    private var actions: some View {
        switch media.kind {
        case .dash:
            Text("DASH streams aren\u{2019}t supported yet. Try Record screen in the menu.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .video, .audio:
            Button {
                DownloadManager.shared.addFile(url: media.url, fileName: nil, page: media.pageURL, from: model)
                added()
            } label: {
                Label { Text("Download") } icon: { Image(systemName: "arrow.down.circle") }
            }
            .buttonStyle(.bordered)
            .disabled(media.url.scheme != "https")
        case .hls:
            if let info {
                if info.isProtected {
                    Text("Protected with DRM: it can\u{2019}t be downloaded. Record screen in the menu can still capture it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 10) {
                        if info.qualities.count > 1 {
                            Picker(selection: Binding(get: { choice ?? info.qualities.first?.url }, set: { choice = $0 })) {
                                ForEach(info.qualities) { quality in
                                    Text(verbatim: quality.label).tag(Optional(quality.url))
                                }
                            } label: {
                                Text("Quality")
                            }
                            .pickerStyle(.menu)
                        }
                        Button {
                            download(info)
                        } label: {
                            if info.isLive {
                                Label { Text("Record") } icon: { Image(systemName: "record.circle") }
                            } else {
                                Label { Text("Download") } icon: { Image(systemName: "arrow.down.circle") }
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(info.isLive ? .red : .accentColor)
                    }
                }
            } else if loadFailed {
                Text("The stream\u{2019}s playlist couldn\u{2019}t be read. It may need the video to play first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func loadInfo() async {
        guard media.kind == .hls, info == nil else { return }
        let cookies = model.webView?.configuration.websiteDataStore.httpCookieStore
        let headers = await DownloadManager.requestHeaders(
            page: media.pageURL,
            cookies: cookies,
            userAgent: DownloadManager.shared.userAgent
        )
        do {
            info = try await StreamInfo.load(media.url, headers: headers)
        } catch {
            loadFailed = true
            // Only a guess, and not a playlist after all: not a video.
            if media.isGuess { model.pageMedia.removeAll { $0.url == media.url } }
        }
    }

    private func download(_ info: StreamInfo) {
        let quality = info.qualities.first { $0.url == choice } ?? info.qualities.first
        guard let quality else { return }
        let title = media.pageTitle.isEmpty ? DownloadManager.fileName(from: media.url) : media.pageTitle
        DownloadManager.shared.addStream(
            url: quality.url,
            audioURL: quality.audioURL,
            title: title,
            quality: info.qualities.count > 1 ? quality.label : nil,
            isLive: info.isLive,
            page: media.pageURL,
            from: model
        )
        added()
    }

    private func added() {
        model.showNotice(String(localized: "Added to Downloads"), symbol: "arrow.down.circle")
        done()
    }
}

// MARK: - Links

private struct PageLinkList: View {
    let model: MiniBrowserModel
    let done: () -> Void

    @State private var links: [PageMedia.Link]?
    /// The links by kind, worked out once when they're read rather than at
    /// every tick of a box (a page can have thousands).
    @State private var groups: [LinkGroup] = []
    @State private var selected: Set<URL> = []

    struct LinkGroup: Identifiable {
        let category: PageMedia.Link.Category
        let links: [PageMedia.Link]
        var id: PageMedia.Link.Category { category }
    }

    static func grouped(_ links: [PageMedia.Link]) -> [LinkGroup] {
        let byCategory = Dictionary(grouping: links, by: \.category)
        return PageMedia.Link.Category.allCases.compactMap { category in
            byCategory[category].map { LinkGroup(category: category, links: $0) }
        }
    }

    var body: some View {
        Group {
            if let links {
                if links.isEmpty {
                    ContentUnavailableView {
                        Label { Text("No file links on this page") } icon: { Image(systemName: "link") }
                    } description: {
                        Text("Links to videos, music, pictures, archives, documents and apps show here.")
                    }
                } else {
                    list(links)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            guard links == nil, let webView = model.webView else {
                if links == nil { links = [] }
                return
            }
            let found = await PageMedia.links(in: webView)
            groups = Self.grouped(found)
            links = found
        }
    }

    private func list(_ links: [PageMedia.Link]) -> some View {
        List {
            // Only the categories that have links, so each one is one section.
            ForEach(groups) { entry in
                let category = entry.category
                let group = entry.links
                Section {
                    ForEach(group) { link in
                        row(link)
                    }
                } header: {
                    HStack {
                        Text(Self.title(category))
                        Spacer()
                        Button {
                            let usable = group.filter { $0.url.scheme == "https" }.map(\.url)
                            if usable.allSatisfy(selected.contains) {
                                selected.subtract(usable)
                            } else {
                                selected.formUnion(usable)
                            }
                        } label: {
                            Text("Select all")
                                .font(.footnote)
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                for link in links where selected.contains(link.url) {
                    DownloadManager.shared.addFile(url: link.url, fileName: nil, page: model.pageURL, from: model)
                }
                model.showNotice(
                    String(localized: "Added \(selected.count) to Downloads"),
                    symbol: "arrow.down.circle"
                )
                done()
            } label: {
                Text("Download \(selected.count)")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(selected.isEmpty)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func row(_ link: PageMedia.Link) -> some View {
        let secure = link.url.scheme == "https"
        let isOn = selected.contains(link.url)
        return Button {
            if isOn { selected.remove(link.url) } else { selected.insert(link.url) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isOn ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: link.fileName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: secure ? (link.text.isEmpty ? (link.url.host ?? "") : link.text) : String(localized: "Not secure (http): can\u{2019}t be added"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!secure)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private static func title(_ category: PageMedia.Link.Category) -> LocalizedStringKey {
        switch category {
        case .video: "Videos"
        case .audio: "Music and audio"
        case .image: "Pictures"
        case .archive: "Archives"
        case .document: "Documents"
        case .app: "Apps and disk images"
        case .other: "Other files"
        }
    }
}

// MARK: - Adding links by hand

/// Paste one or more links (JDownloader's "Add links"): files and HLS
/// streams alike.
struct AddLinksSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var adding = false
    @FocusState private var focused: Bool

    /// Built once: the links are found again with every keystroke.
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private var links: [URL] {
        guard let detector = Self.detector else { return [] }
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var seen = Set<URL>()
        return matches.compactMap(\.url).filter { $0.scheme == "https" && seen.insert($0).inserted }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 160)
                        .font(.callout.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($focused)
                } footer: {
                    Text("One or more HTTPS links, to files or to .m3u8 streams. Links that need you to be signed in work best started from their page.")
                }
                Section {
                    Button {
                        if let pasted = UIPasteboard.general.string {
                            text = text.isEmpty ? pasted : text + "\n" + pasted
                        }
                    } label: {
                        Label { Text("Paste") } icon: { Image(systemName: "doc.on.clipboard") }
                    }
                }
            }
            .navigationTitle(Text("Add links"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("Cancel") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        add()
                    } label: {
                        Text("Add \(links.count)")
                    }
                    .disabled(links.isEmpty || adding)
                }
            }
            .onAppear { focused = true }
        }
    }

    private func add() {
        adding = true
        let list = links
        Task { @MainActor in
            for url in list {
                if PageMedia.kind(of: url) == .hls {
                    let info = try? await StreamInfo.load(url, headers: RequestHeaders(userAgent: DownloadManager.shared.userAgent))
                    let best = info?.qualities.first
                    DownloadManager.shared.addStream(
                        url: best?.url ?? url,
                        audioURL: best?.audioURL,
                        title: DownloadManager.fileName(from: url),
                        quality: (info?.qualities.count ?? 0) > 1 ? best?.label : nil,
                        isLive: info?.isLive ?? false,
                        page: nil,
                        from: nil
                    )
                } else {
                    DownloadManager.shared.addFile(url: url, fileName: nil, page: nil, from: nil)
                }
            }
            dismiss()
        }
    }
}
