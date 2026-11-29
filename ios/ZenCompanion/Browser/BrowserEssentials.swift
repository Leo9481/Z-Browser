import Observation
import SwiftUI

/// A page pinned to the top of the tab overview: its saved address and name.
struct BrowserEssential: Codable, Identifiable, Equatable {
    var id = UUID()
    var url: URL
    var title: String
}

/// The browser's own Essentials, separate from Zen's synced ones. The list
/// is kept; each essential's page is not: it starts at the saved address
/// whenever it is opened after the app quit, or after its ⟳.
@MainActor
@Observable
final class BrowserEssentials {
    static let shared = BrowserEssentials()

    private(set) var items: [BrowserEssential] = []

    private static let key = "browserEssentials.items"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([BrowserEssential].self, from: data) {
            items = saved
        }
    }

    func item(_ id: UUID) -> BrowserEssential? {
        items.first { $0.id == id }
    }

    /// The essential already saved for this address, if any.
    func item(for url: URL) -> BrowserEssential? {
        items.first { Self.sameAddress($0.url, url) }
    }

    @discardableResult
    func add(url: URL, title: String) -> BrowserEssential {
        if let existing = item(for: url) { return existing }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = BrowserEssential(url: url, title: trimmed.isEmpty ? (url.host ?? url.absoluteString) : trimmed)
        items.append(item)
        save()
        return item
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        save()
    }

    func move(_ id: UUID, by offset: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }), items.indices.contains(index + offset) else { return }
        items.swapAt(index, index + offset)
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: Self.key)
    }

    /// The same page: scheme and a trailing slash or fragment don't count.
    private static func sameAddress(_ a: URL, _ b: URL) -> Bool {
        func key(_ url: URL) -> String {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.fragment = nil
            components?.scheme = nil
            var text = components?.string ?? url.absoluteString
            while text.hasSuffix("/") { text.removeLast() }
            return text.lowercased()
        }
        return key(a) == key(b)
    }
}

/// How the Essentials panel lays out: square-ish tiles, as many across as
/// the window has room for (4 on a phone, more on iPad), scrolling sideways
/// past that.
enum EssentialsLayout {
    static let tileHeight: CGFloat = 60
    static let gap: CGFloat = 10

    static func perRow(width: CGFloat) -> Int {
        switch width {
        case 1100...: 10
        case 850...: 8
        case 600...: 6
        default: 4
        }
    }

    static func tileWidth(width: CGFloat) -> CGFloat {
        let count = CGFloat(perRow(width: width))
        return max(44, (width - PageGridGeometry.sideInset * 2 - gap * (count - 1)) / count)
    }

    /// The room the panel takes above the grid; none when it isn't shown.
    static func height(shown: Bool) -> CGFloat {
        shown ? tileHeight + PageGridGeometry.topGap : 0
    }
}

/// The panel at the top of the tab overview. A tap opens the essential's
/// page; ⟳ (shown while it has one) unloads it back to its saved address.
struct EssentialsPanel: View {
    let pages: OpenPagesStore
    let width: CGFloat
    var onOpen: (BrowserEssential) -> Void

    @State private var essentials = BrowserEssentials.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tileWidth = EssentialsLayout.tileWidth(width: width)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: EssentialsLayout.gap) {
                ForEach(essentials.items) { item in
                    EssentialTile(
                        item: item,
                        page: pages.essentialPage(item.id),
                        isActive: pages.essentialPage(item.id)?.id == pages.activeID,
                        size: CGSize(width: tileWidth, height: EssentialsLayout.tileHeight),
                        scheme: scheme,
                        onOpen: { onOpen(item) },
                        onReset: { pages.resetEssential(item.id) },
                        onRemove: {
                            pages.resetEssential(item.id)
                            essentials.remove(item.id)
                        },
                        onMove: { essentials.move(item.id, by: $0) },
                        isFirst: item.id == essentials.items.first?.id,
                        isLast: item.id == essentials.items.last?.id
                    )
                }
            }
            .padding(.horizontal, PageGridGeometry.sideInset)
        }
        .scrollDisabled(essentials.items.count <= EssentialsLayout.perRow(width: width))
        .frame(height: EssentialsLayout.tileHeight)
    }
}

private struct EssentialTile: View {
    let item: BrowserEssential
    let page: OpenPage?
    let isActive: Bool
    let size: CGSize
    let scheme: ColorScheme
    let onOpen: () -> Void
    let onReset: () -> Void
    let onRemove: () -> Void
    let onMove: (Int) -> Void
    let isFirst: Bool
    let isLast: Bool

    @State private var turns: Double = 0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Palette.liftCornerRadius, style: .continuous)
        Button(action: onOpen) {
            ZStack {
                shape.fill(Palette.lift(scheme))
                Favicon(urlString: item.url.absoluteString, size: 26)
            }
            .frame(width: size.width, height: size.height)
            .overlay {
                // The one open now: the overview's own accent, a ring.
                if isActive {
                    shape.strokeBorder(Palette.ink(scheme).opacity(0.55), lineWidth: 2)
                }
            }
            .contentShape(shape)
            .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if page != nil {
                Button {
                    withAnimation(.easeInOut(duration: 0.45)) { turns += 1 }
                    onReset()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Palette.ink(scheme).opacity(0.8))
                        .rotationEffect(.degrees(turns * 360))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Palette.background(scheme)))
                        .overlay(Circle().strokeBorder(Palette.ink(scheme).opacity(0.12)))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .offset(x: 9, y: -9)
                .accessibilityLabel(Text("Reset \(item.title)"))
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: page != nil)
        .contextMenu {
            Button { onMove(-1) } label: { Label { Text("Move left") } icon: { Image(systemName: "arrow.left") } }
                .disabled(isFirst)
            Button { onMove(1) } label: { Label { Text("Move right") } icon: { Image(systemName: "arrow.right") } }
                .disabled(isLast)
            if page != nil {
                Button(action: onReset) { Label { Text("Reset to saved page") } icon: { Image(systemName: "arrow.clockwise") } }
            }
            Button(role: .destructive, action: onRemove) {
                Label { Text("Remove from Essentials") } icon: { Image(systemName: "pin.slash") }
            }
        }
        .accessibilityLabel(Text(item.title))
    }
}
