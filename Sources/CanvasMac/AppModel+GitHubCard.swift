import Base
import Foundation
import Runtime
import Stage

/// Nothing here throws: any failure is nil and the caller falls back to the web preview.
enum GitHubCLI {
    static let timeoutSeconds: TimeInterval = 15

    static func read(_ ref: GitHubRef) async -> GitHubSnapshot? {
        await Task.detached(priority: .userInitiated) { () -> GitHubSnapshot? in
            guard let gh = ShellCurrentStateReader.locate("gh") else {
                AppModel.trace("github card: gh not installed")
                return nil
            }
            guard let output = try? ProcessRunner.run(
                binary: gh, args: ref.cliArguments,
                idleTimeout: timeoutSeconds, readerGrace: 0.2, label: "github-card"
            ) else {
                AppModel.trace("github card: gh did not run for \(ref.shortName)")
                return nil
            }
            guard output.status == 0 else {
                AppModel.trace("github card: gh exited \(output.status) for \(ref.shortName)")
                return nil
            }
            do {
                return try GitHubSnapshot.decode(output.stdout, ref: ref, fetchedAt: Date())
            } catch {
                AppModel.trace("github card: undecodable answer for \(ref.shortName): \(error)")
                return nil
            }
        }.value
    }
}

/// When the CLI cannot answer, the card is swapped under the same island id for the Preview island.
@MainActor
final class GitHubCLILinkHandler: PastedLinkHandler {
    private let onFailure: (String) -> Void

    init(onFailure: @escaping (String) -> Void) {
        self.onFailure = onFailure
    }

    func accepts(_ url: URL) -> Bool { GitHubRef.parse(url.absoluteString) != nil }

    func open(_ url: URL, islandID: String, on coordinator: BoardCanvasCoordinator) throws {
        guard let ref = GitHubRef.parse(url.absoluteString) else { return }
        try coordinator.addGitHubCard(url: ref.url, title: ref.shortName, id: islandID)
        // A PR's content is read from GitHub's API with its files elsewhere; only issues and repos take it from here.
        let store = PastedContentStore.shared
        let readsContent = ref.kind != .pullRequest
        if readsContent { store.expect(.host, islandID: islandID) }
        Task { @MainActor [onFailure] in
            if let snapshot = await GitHubCLI.read(ref) {
                try? coordinator.setGitHubSnapshot(snapshot, islandID: islandID)
                Trace.line("github card: filled \(ref.shortName)")
                if ref.kind == .pullRequest, let checks = snapshot.checks {
                    SourceRecordStore.shared.noteChecks(pr: ref.shortName, passed: checks.passed,
                                                        failed: checks.failed, pending: checks.pending)
                    SourceRecordStore.shared.noteFailedChecks(pr: ref.shortName, names: checks.failedNames ?? [])
                    Trace.line("source checks noted pr=\(ref.shortName) passed=\(checks.passed)"
                               + " failed=\(checks.failed) pending=\(checks.pending)")
                }
                if readsContent { store.finish(.host, islandID: islandID, snapshot.pastedContent) }
                return
            }
            store.expect(.page, islandID: islandID)
            if readsContent {
                store.finish(.host, islandID: islandID, .unreadable("the GitHub CLI could not read it"))
            }
            guard coordinator.document[islandID] != nil else { return }
            coordinator.removeIsland(islandID: islandID)
            do {
                let trust = try PreviewTrust.forUserEnteredURL(ref.url.absoluteString)
                try coordinator.revealPreview(url: ref.url.absoluteString, title: ref.shortName,
                                              viewport: .desktop, trust: trust, islandID: islandID)
                Trace.line("github card: fell back to preview for \(ref.shortName)")
            } catch {
                onFailure("Couldn’t open that link on the board.")
            }
        }
    }
}

extension AppModel {

    var pastedLinkRouter: PastedLinkRouter {
        PastedLinkRouter(handlers: [
            GitHubCLILinkHandler(onFailure: { [weak self] in self?.showRefusal($0) }),
        ])
    }

    /// A walk is spoken, so with the mic off the click starts the call first; its mic stays shut until Bicycle speaks, and a second click while starting is ignored.
    func walkPullRequest(boardID: UUID, islandID: String) {
        guard walkStarting.insert(islandID).inserted else {
            Trace.line("walk-pr click ignored: walk already starting island=\(islandID)")
            return
        }
        Trace.line("walk-pr click island=\(islandID)")
        Task { @MainActor in
            defer { walkStarting.remove(islandID) }
            async let material: Void = rewarmPullRequestMaterial(boardID: boardID, cardIsland: islandID)
            let live = await startCallForWalk(boardID: boardID)
            await material
            Trace.line("walk-pr call live=\(live) island=\(islandID)")
            islandAction(boardID: boardID, islandID: islandID, action: IslandAction(
                actionType: "continue_conversation", paramsJSON: "{}",
                message: Decide.BoardState.PullRequestInPlay.walkClickText))
        }
    }

    /// The diff lives only in memory, so after a restart a walk re-runs the paste preparation and waits up to 4 s for stage A.
    private func rewarmPullRequestMaterial(boardID: UUID, cardIsland: String) async {
        guard let url = canvasRegistry.coordinator(for: boardID)?.document[cardIsland]?.island?.github?.url,
              let pr = PullRequestRef.first(in: url.absoluteString) else { return }
        let store = PullRequestMaterialStore.shared
        func has() -> Bool {
            guard let entry = store.entry(board: boardID) else { return false }
            return entry.pr == pr && !entry.diff.isEmpty
        }
        if has() { return }
        Trace.line("walk-pr material missing pr=\(pr.shortName) board=\(boardID.uuidString.prefix(8)): preparing again")
        stagingFactory.changeMaps?.prepareOnPaste(pr, boardID: boardID, card: cardIsland)
        startPastePlan(pr, boardID: boardID, cardIsland: cardIsland)
        let started = ContinuousClock.now
        for _ in 0..<20 where !has() {
            try? await Task.sleep(for: .milliseconds(200))
        }
        let ms = (ContinuousClock.now - started).components
        Trace.line("walk-pr material \(has() ? "ready" : "still missing") pr=\(pr.shortName)"
                   + " ms=\(ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000)")
    }

    private func startCallForWalk(boardID: UUID) async -> Bool {
        if voice.conversation.status == .live { return true }
        guard let board = manager.boards.first(where: { $0.id == boardID }),
              let session = session(for: board) else { return false }
        if voice.conversation.status != .starting {
            voice.holdMicUntilSpeech()
            await voice.startConversation(session: session, repoPath: session.cwd)
        }
        for _ in 0..<50 where voice.conversation.status != .live {
            try? await Task.sleep(for: .milliseconds(200))
        }
        return voice.conversation.status == .live
    }

    /// A failed refresh keeps the last snapshot rather than swapping the card.
    func refreshGitHubCard(islandID: String, boardID: UUID) {
        guard let coordinator = canvasRegistry.coordinator(for: boardID),
              let url = coordinator.document[islandID]?.island?.github?.url,
              let ref = GitHubRef.parse(url.absoluteString) else { return }
        Task { @MainActor in
            guard let snapshot = await GitHubCLI.read(ref) else {
                showRefusal("GitHub CLI couldn’t refresh \(ref.shortName).")
                return
            }
            try? coordinator.setGitHubSnapshot(snapshot, islandID: islandID)
        }
    }
}
