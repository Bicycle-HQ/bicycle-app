import Base
import Perceive
import Observation
import SwiftUI

// Without a toast, a paste and a broken key press look the same. No shadow, transition or animation (DESIGN.md).

@MainActor
@Observable
final class PasteBanner {
    struct Shown: Equatable {
        let boardID: UUID
        let text: PasteToastText
    }

    private(set) var shown: Shown?

    /// Gone before the turn's answer arrives.
    static let lifetime: TimeInterval = 2.5

    /// Restarted on every paste, so each paste gets its full lifetime.
    @ObservationIgnored private var dismissal: Task<Void, Never>?

    func show(_ item: PastedItem, talkIsOn: Bool, boardID: UUID) {
        dismissal?.cancel()
        shown = Shown(boardID: boardID, text: PasteToastText.make(item, talkIsOn: talkIsOn))
        dismissal = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.lifetime * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.shown = nil
        }
    }
}

struct PasteToast: View {
    let banner: PasteBanner
    let boardID: UUID
    /// A permission question wins the slot.
    let suppressed: Bool

    var body: some View {
        if !suppressed, let shown = banner.shown, shown.boardID == boardID {
            row(shown.text)
                .padding(.horizontal, Space.xxl)
                .padding(.vertical, Space.lg)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Space.xl))
                .overlay(RoundedRectangle(cornerRadius: Space.xl).stroke(.quaternary))
                .padding(Space.xxl)
                .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func row(_ text: PasteToastText) -> some View {
        // Muted when Talk is off: one accent in view at a time (DESIGN.md).
        let tint: Color = text.isMuted ? .secondary : .accentColor

        HStack(spacing: Space.md) {
            Image(systemName: text.symbolName)
                .font(Typography.body)
                .foregroundStyle(tint)
            Text(text.title)
                .font(Typography.body.weight(.semibold))
            Text(text.kindWord)
                .statusPill(tint)
            Text(text.preview)
                .font(Typography.code)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                // Middle truncation keeps the repository (head) and the PR number (tail).
                .truncationMode(.middle)
            if let pill = text.pullRequestPill {
                Text(pill)
                    .statusPill(.secondary)
            }
            if let hint = text.talkHint {
                Text(hint)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
