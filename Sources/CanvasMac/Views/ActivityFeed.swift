import Base
import SwiftUI

// Shared by the ledger's look-up and dispatch rows so their expansion rule cannot drift.

/// Oldest first, like a terminal.
struct ActivityLines: View {
    let lines: [String]
    /// `nil` shows all.
    var limit: Int? = LookupActivity.inlineLineLimit
    var truncates: Bool = true

    /// Indexed against the whole feed so a line keeps its identity as the window slides.
    private var window: [(offset: Int, element: String)] {
        let all = Array(lines.enumerated()).map { (offset: $0.offset, element: $0.element) }
        guard let limit else { return all }
        return Array(all.suffix(limit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ForEach(window, id: \.offset) { line in
                Text(line.element)
                    .font(Typography.label)
                    .foregroundStyle(style(for: line.element))
                    .lineLimit(truncates ? 1 : nil)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A refusal is the one line a person can act on mid-run.
    private func style(for line: String) -> AnyShapeStyle {
        LookupActivity.isBlocked(line) ? AnyShapeStyle(Palette.warning) : AnyShapeStyle(.secondary)
    }
}

/// Opens while live, closes when done, until the person toggles it (`LookupActivity.FeedExpansion`). The row owns the state so it can hide its inline glance.
struct ActivityDisclosure<Content: View>: View {
    let title: String
    let isLive: Bool
    @Binding var expansion: LookupActivity.FeedExpansion
    @ViewBuilder let content: () -> Content

    var body: some View {
        DisclosureGroup(title, isExpanded: Binding(
            get: { expansion.isOpen },
            set: { expansion.personSet($0) }
        )) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, Space.xs)
        }
        .font(Typography.label)
        .onChange(of: isLive) { _, live in expansion.liveChanged(to: live) }
    }
}
