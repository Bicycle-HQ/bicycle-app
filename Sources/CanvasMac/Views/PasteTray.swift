import AppKit
import Base
import Observation
import Stage
import SwiftUI

// Mirrors `CanvasCoordinatorRegistry`'s paste list for SwiftUI; the registry says which board changed. Nothing polls.

@MainActor
@Observable
final class PasteTray {
    private(set) var items: [UUID: [PastedItem]] = [:]

    @ObservationIgnored private var thumbnails: [UUID: NSImage] = [:]

    /// A change off the main thread hops to the main actor first.
    func observe(_ registry: CanvasCoordinatorRegistry) {
        registry.observePastes { [weak self] boardID in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.refresh(boardID, from: registry) }
            } else {
                Task { @MainActor [weak self] in self?.refresh(boardID, from: registry) }
            }
        }
    }

    func refresh(_ boardID: UUID, from registry: CanvasCoordinatorRegistry) {
        let current = registry.pastedItems(for: boardID)
        items[boardID] = current.isEmpty ? nil : current
        let kept = Set(items.values.flatMap { $0 }.map(\.id))
        thumbnails = thumbnails.filter { kept.contains($0.key) }
    }

    func items(for boardID: UUID) -> [PastedItem] { items[boardID] ?? [] }

    func thumbnail(for item: PastedItem) -> NSImage? {
        guard item.kind == .image else { return nil }
        if let cached = thumbnails[item.id] { return cached }
        guard let image = NSImage(contentsOfFile: item.text) else { return nil }
        thumbnails[item.id] = image
        return image
    }
}

struct PasteTrayStrip: View {
    let tray: PasteTray
    let boardID: UUID
    let onOpen: (PastedItem) -> Void
    let onRemove: (PastedItem) -> Void

    static let chipHeight: CGFloat = 44
    static let height: CGFloat = chipHeight + 2 * Space.sm
    static let maxWidth: CGFloat = 560

    var body: some View {
        let items = tray.items(for: boardID)
        if !items.isEmpty {
            ViewThatFits(in: .horizontal) {
                row(items)
                ScrollView(.horizontal, showsIndicators: false) { row(items) }
            }
            .padding(Space.sm)
            .glassPanel(RoundedRectangle(cornerRadius: Space.xxl, style: .continuous))
            .frame(maxWidth: Self.maxWidth)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Pasted into the conversation")
        }
    }

    private func row(_ items: [PastedItem]) -> some View {
        HStack(spacing: Space.sm) {
            ForEach(items, id: \.id) { item in
                PasteChip(item: item, thumbnail: tray.thumbnail(for: item),
                          onOpen: { onOpen(item) }, onRemove: { onRemove(item) })
            }
        }
    }
}

private struct PasteChip: View {
    let item: PastedItem
    let thumbnail: NSImage?
    let onOpen: () -> Void
    let onRemove: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var hovering = false
    @FocusState private var openFocused: Bool
    @FocusState private var removeFocused: Bool

    private var showsRemove: Bool { hovering || openFocused || removeFocused || voiceOver }

    var body: some View {
        Button(action: onOpen) { face }
            .buttonStyle(.plain)
            .focused($openFocused)
            .help(helpText)
            .accessibilityLabel(accessibilityName)
            .accessibilityHint("Opens it on the board")
            .accessibilityAction(named: "Remove from the conversation", onRemove)
            .overlay(alignment: .topTrailing) {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Glass.ink(scheme))
                        .frame(width: 16, height: 16)
                        .background(Glass.bubble(scheme), in: Circle())
                        .overlay(Circle().strokeBorder(Glass.edge(scheme), lineWidth: 1))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focused($removeFocused)
                .offset(x: 5, y: -5)
                .opacity(showsRemove ? 1 : 0)
                .allowsHitTesting(showsRemove)
                .help("Remove from the conversation")
                .accessibilityLabel("Remove \(accessibilityName) from the conversation")
            }
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.18), value: showsRemove)
    }

    @ViewBuilder
    private var face: some View {
        if let thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: thumbnailWidth(thumbnail), height: PasteTrayStrip.chipHeight)
                .clipShape(RoundedRectangle(cornerRadius: Space.md, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Space.md, style: .continuous)
                    .strokeBorder(Glass.edge(scheme), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: Space.md, style: .continuous))
        } else {
            HStack(spacing: Space.sm) {
                Image(systemName: symbolName)
                    .font(Typography.body)
                    .foregroundStyle(Glass.ink2(scheme))
                Text(item.chipLabel)
                    .font(Typography.body.weight(.medium))
                    .foregroundStyle(Glass.ink(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 180, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, Space.xl)
            .frame(height: PasteTrayStrip.chipHeight)
            .background(hovering ? Glass.bubble(scheme) : Glass.chip(scheme),
                        in: RoundedRectangle(cornerRadius: Space.md, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Space.md, style: .continuous))
        }
    }

    /// Clamped so one panorama cannot take the row.
    private func thumbnailWidth(_ image: NSImage) -> CGFloat {
        guard image.size.height > 0 else { return PasteTrayStrip.chipHeight }
        let width = PasteTrayStrip.chipHeight * image.size.width / image.size.height
        return min(max(width, PasteTrayStrip.chipHeight * 0.75), PasteTrayStrip.chipHeight * 2)
    }

    private var symbolName: String {
        switch item.kind {
        case .link: return "link"
        case .text: return "text.alignleft"
        case .image: return "photo"
        }
    }

    private var accessibilityName: String {
        switch item.kind {
        case .image: return "image \(item.chipLabel)"
        case .link: return "link \(item.chipLabel)"
        case .text: return "text \(item.chipLabel)"
        }
    }

    private var helpText: String {
        switch item.kind {
        case .image: return "Open \(item.chipLabel)"
        case .link: return item.text
        case .text: return "Open the pasted text (\(item.wordCount) words)"
        }
    }
}
