import AppKit
import Base
import AssemblyCore
import SwiftUI

/// "Share link": anyone with the link views the board on the web; it follows the board through cloud sync.
extension AppModel {
    static let publicBoardBase = "https://app.usebicycle.app/b/"

    /// Only boards without their own folder (none, or the default workspace) and without agent sessions.
    func canShareLink(_ board: Board) -> Bool {
        !manager.hasFilesPanel(board) && (board.sessions ?? []).isEmpty && board.resumedSession == nil
    }

    func shareLink(_ board: Board) {
        guard canShareLink(board) else { return }
        guard BicycleAccount.shared.isSignedIn else { return BicycleSignInPanel.shared.show() }
        shareSheetBoard = board
    }

    /// Uploads the board, then returns its link, nil while not shared.
    func sharedLink(_ board: Board) async throws -> String? {
        let sync = try cloudSync()
        await sync.push(board.id)
        guard let meta = try await sync.cloud.get(board.id)?.meta else { throw ShareFailure.notUploaded }
        return meta.publicSlug.map { Self.publicBoardBase + $0 }
    }

    func setLinkShared(_ board: Board, _ shared: Bool) async throws -> String? {
        try await cloudSync().cloud.setVisibility(board.id, public: shared).map { Self.publicBoardBase + $0 }
    }

    private func cloudSync() throws -> HostBoardSync {
        if boardCloudSync == nil {
            AppSettings.setSyncBoardsToCloud(true)
            installBoardCloudSync()
        }
        guard let sync = boardCloudSync else { throw ShareFailure.noSync }
        return sync
    }
}

enum ShareFailure: LocalizedError {
    case noSync, notUploaded
    var errorDescription: String? {
        switch self {
        case .noSync: "Board sync could not start."
        case .notUploaded: "The board could not be uploaded to Bicycle Cloud."
        }
    }
}

/// The share sheet: one toggle, and the link with a Copy button while it is on.
struct ShareLinkSheet: View {
    let board: Board
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var link: String?
    @State private var loading = true
    @State private var busy = false
    @State private var copied = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share “\(board.name)”").font(.headline)
            if loading {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Uploading the board…") }
                    .foregroundStyle(.secondary)
            } else {
                Toggle("Anyone with the link can view", isOn: Binding(get: { link != nil }, set: toggle))
                    .toggleStyle(.switch)
                    .disabled(busy)
                Text(link == nil
                     ? "Viewers see the islands, whiteboard and conversation. They sign in to ask a question on their own copy."
                     : "Your edits show on the link as you work. Copies people made stay theirs.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let link {
                    HStack {
                        Text(link).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        Button(copied ? "Copied" : "Copy Link") { copy(link) }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
            if let failure { Text(failure).font(.callout).foregroundStyle(.red) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20)
        .frame(width: 420)
        .task { await run { link = try await model.sharedLink(board) }; loading = false }
    }

    private func toggle(_ on: Bool) {
        Task {
            busy = true
            await run {
                link = try await model.setLinkShared(board, on)
                if let link { copy(link) }
            }
            busy = false
        }
    }

    private func copy(_ link: String) {
        AppKitSurfaces.copyToClipboard(link)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private func run(_ work: () async throws -> Void) async {
        do {
            try await work()
            failure = nil
        } catch {
            Trace.line("share-link: failed: \(error.localizedDescription)")
            failure = "Couldn't change the link: \(error.localizedDescription)"
        }
    }
}
