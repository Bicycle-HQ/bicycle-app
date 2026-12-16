import Base
import SwiftUI

/// Agents searching a broad folder make macOS ask for access in Bicycle's name.
// Warn and offer, do not refuse.
struct BroadFolderNotice: View {
    let board: Board

    @Environment(\.colorScheme) private var scheme
    @State private var choosing = false
    private var state: BroadFolderNoticeState { .shared }

    var body: some View {
        if let words = ProtectedFolders.broadFolderName(board.cwd), !state.dismissed.contains(board.id) {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text("This board works in \(words).")
                    .font(.system(size: 12, weight: .semibold))
                Text("Agents that search it can reach Desktop, Documents and Downloads, and macOS may then ask Bicycle for access. A project folder avoids that.")
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.md) {
                    Button("Choose a project folder") { choosing = true }
                    Button("Not now") { state.dismissed.insert(board.id) }
                        .buttonStyle(.link)
                }
                .controlSize(.small)
            }
            .foregroundStyle(Glass.ink2(scheme))
            .frame(maxWidth: 340, alignment: .leading)
            .padding(Space.lg)
            .glassPanel(RoundedRectangle(cornerRadius: 12))
            .padding(Space.lg)
            .accessibilityIdentifier("broad-folder-notice")
            .sheet(isPresented: $choosing) { NewBoardSheet() }
        }
    }
}

@MainActor
@Observable
final class BroadFolderNoticeState {
    static let shared = BroadFolderNoticeState()
    var dismissed: Set<UUID> = []
}
