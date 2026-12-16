import SwiftUI
import Work

/// A finished or failed background task is always told on its board, mic on or off.
struct FinishedResultNotice: View {
    let boardID: UUID

    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let unread = model.unreadResults(boardID: boardID)
        if let newest = unread.last {
            let failed = newest.kind == .error
            HStack(spacing: Space.md) {
                Image(systemName: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(failed ? Palette.warning : Palette.success)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(unread.count > 1 ? "\(unread.count) background tasks are done"
                         : failed ? "A background task failed" : "A background task finished")
                        .font(.system(size: 12, weight: .semibold))
                    if let detail = newest.detail ?? Optional(newest.sessionLabel), !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 12))
                            .lineLimit(2)
                    }
                }
                if model.resultIsland(boardID: boardID, runID: newest.runID) != nil {
                    Button("Show") { model.showResult(newest) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                Button { model.closeResult(newest) } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Close")
                .accessibilityLabel("Close")
            }
            .foregroundStyle(Glass.ink2(scheme))
            .padding(.horizontal, Space.lg)
            .padding(.vertical, Space.md)
            .frame(maxWidth: 480)
            .glassPanel(RoundedRectangle(cornerRadius: 12))
            .accessibilityIdentifier("finished-result-notice")
        }
    }
}
