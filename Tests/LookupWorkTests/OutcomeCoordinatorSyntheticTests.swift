import Foundation
import Testing
@testable import Base
@testable import Work

/// Completion for an agent that publishes no Stop event (VOI-88).
///
/// Every card Canvas has ever built began with a `StopEvent` reaching
/// `handle` and a `TurnWindow` being cut from a Claude transcript. A Codex
/// run has neither: it writes nothing into `~/.canvas-mac/events`, and its
/// rollout is not a file `DigestExtractor` can read. Its completion IS
/// process exit.
///
/// So the caller builds the digest from evidence it gathered itself and
/// hands it in here. Everything downstream — the card, its persistence, the
/// dispatch ledger's correlation row, the agent's reply as a conversation
/// turn, `onCorrelated`, `onResolved` — is the SAME path a Stop event takes.
/// Nothing below this entry point learns which agent produced the work.
@MainActor
@Suite("OutcomeCoordinator — completion with no Stop event behind it")
struct OutcomeCoordinatorSyntheticTests {

    private final class Ledger: ConversationLedger, DispatchLedger, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var order: [String] = []
        private(set) var turns: [(scope: ConversationScope, text: String)] = []
        private(set) var correlatedTokens: [String] = []

        func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {
            lock.lock(); defer { lock.unlock() }
            turns.append((scope, text)); order.append("turn")
        }
        func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}
        func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] { [] }
        func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] { [] }
        func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? { nil }
        func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {}
        func unsummarisedTokens(_ scope: ConversationScope) throws -> Int { 0 }
        func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws {
            lock.lock(); defer { lock.unlock() }; order.append("sent")
        }
        func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID,
                              promptID: String, window: TurnWindow) throws {
            lock.lock(); defer { lock.unlock() }
            order.append("correlated"); correlatedTokens.append(token)
        }
        func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws {
            lock.lock(); defer { lock.unlock() }; order.append("abandoned")
        }
        func openDispatches() throws -> [String: [PendingDispatch]] { [:] }
    }

    private struct Harness {
        let tracker: DispatchTracker
        let coordinator: OutcomeCoordinator
        let ledger: Ledger
        let directory: URL
    }

    private func harness() throws -> Harness {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("outcome-synth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ledger = Ledger()
        let tracker = DispatchTracker(ledger: ledger)
        let coordinator = OutcomeCoordinator(
            tracker: tracker,
            store: CanvasStore(directory: directory),
            // Nothing may reach the extractor: there is no transcript to read
            // and spawning a `claude -p` to digest a Codex run would be a bill
            // for a file that does not exist.
            extractor: { _ in
                Issue.record("a synthesised completion must never enqueue an extraction")
                return .failure(.binaryNotFound)
            }
        )
        coordinator.dispatchLedger = ledger
        coordinator.conversationLedger = ledger
        return Harness(tracker: tracker, coordinator: coordinator, ledger: ledger, directory: directory)
    }

    private func digest(summary: String = "Added the endpoint.",
                        changes: [String] = ["Added Sources/App/health.swift"]) -> Digest {
        Digest(summary: summary, changes: changes,
               verification: "Bicycle compared the working tree before and after the run.",
               nextSteps: ["None."], blockers: ["None."],
               completionStatus: .completed, verificationStatus: .verifiedByEvidence,
               evidence: ["git status --porcelain, before and after"])
    }

    @Test("a synthesised completion produces a resolved card, in one step, with no extraction")
    func producesAResolvedCard() throws {
        let h = try harness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        var resolved: [OutcomeCard] = []
        var correlated: [OutcomeCard] = []
        h.coordinator.onResolved = { resolved.append($0) }
        h.coordinator.onCorrelated = { _, _, card in correlated.append(card) }

        h.tracker.record(sessionID: "board-1", boardID: nil, brief: "add a health endpoint",
                         token: "tok-1", transcriptOffset: 0)
        h.coordinator.completeSynthetically(sessionID: "board-1", token: "tok-1", cwd: "/repo",
                                            sessionName: "hello-api", reply: "Added the endpoint.",
                                            digest: digest(), finishedAt: Date())

        #expect(resolved.count == 1, "a card that never resolves is a spinner that never stops")
        #expect(correlated.count == 1, "the Activity row comes from onCorrelated, exactly as lane 1's does")
        guard case let .ready(built) = resolved[0].state else {
            Issue.record("expected .ready, got \(resolved[0].state)"); return
        }
        #expect(built.changes == ["Added Sources/App/health.swift"])
        #expect(resolved[0].resolvedAt != nil)
        #expect(resolved[0].briefExcerpt == "add a health endpoint")
        #expect(resolved[0].repoPath == "/repo")
        #expect(resolved[0].sessionName == "hello-api")
    }

    @Test("the dispatch is closed — nothing is left pending, and the ledger gets its correlation row")
    func closesTheDispatch() throws {
        let h = try harness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.tracker.record(sessionID: "board-1", boardID: nil, brief: "b", token: "tok-1", transcriptOffset: 0)
        #expect(h.tracker.pending(for: "board-1").count == 1)

        h.coordinator.completeSynthetically(sessionID: "board-1", token: "tok-1", cwd: "/repo",
                                            sessionName: "n", reply: "done", digest: digest(),
                                            finishedAt: Date())

        #expect(h.tracker.pending(for: "board-1").isEmpty)
        #expect(h.ledger.correlatedTokens == ["tok-1"], "closed as correlated, not as abandoned")
        #expect(!h.ledger.order.contains("abandoned"))
        #expect(h.ledger.order == ["sent", "turn", "correlated"],
                "reply then closed — the same order the Stop path writes")
    }

    @Test("the card is persisted, so a relaunch still shows the work that was done")
    func persistsTheCard() throws {
        let h = try harness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.tracker.record(sessionID: "board-1", boardID: nil, brief: "b", token: "tok-1", transcriptOffset: 0)
        h.coordinator.completeSynthetically(sessionID: "board-1", token: "tok-1", cwd: "/repo",
                                            sessionName: "n", reply: "done", digest: digest(),
                                            finishedAt: Date())

        let reloaded = try CanvasStore(directory: h.directory).load(sessionID: "board-1")
        #expect(reloaded.count == 1)
        #expect(reloaded.first?.isCleanSuccess == true)
    }

    /// The dispatch belongs to a board, so its reply and its correlation row
    /// must land on the board's scope — the same rule the Stop path follows,
    /// for the same reason: two halves of one dispatch in two transcripts.
    @Test("a board's synthesised completion is recorded against the board")
    func recordsAgainstTheBoard() throws {
        let h = try harness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let board = UUID()
        h.tracker.record(sessionID: "board-1", boardID: board, brief: "b", token: "tok-1", transcriptOffset: 0)
        h.coordinator.completeSynthetically(sessionID: "board-1", token: "tok-1", cwd: "/repo",
                                            sessionName: "n", reply: "it is done", digest: digest(),
                                            finishedAt: Date())
        #expect(h.ledger.turns.map(\.scope) == [.board(id: board, sessionID: "board-1")])
        #expect(h.ledger.turns.map(\.text) == ["it is done"])
    }

    @Test("a token nothing is pending for is ignored rather than inventing a card")
    func unknownTokenIsIgnored() throws {
        let h = try harness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        var resolved = 0
        h.coordinator.onResolved = { _ in resolved += 1 }
        h.coordinator.completeSynthetically(sessionID: "board-1", token: "never-sent", cwd: "/repo",
                                            sessionName: "n", reply: "x", digest: digest(),
                                            finishedAt: Date())
        #expect(resolved == 0)
        #expect(h.ledger.order.isEmpty)
    }

    @Test("an empty reply records no conversation turn, but still closes the dispatch")
    func emptyReplyStillCloses() throws {
        let h = try harness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.tracker.record(sessionID: "board-1", boardID: nil, brief: "b", token: "tok-1", transcriptOffset: 0)
        h.coordinator.completeSynthetically(sessionID: "board-1", token: "tok-1", cwd: "/repo",
                                            sessionName: "n", reply: "   ", digest: digest(),
                                            finishedAt: Date())
        #expect(h.ledger.order == ["sent", "correlated"])
        #expect(h.tracker.pending(for: "board-1").isEmpty)
    }
}

@Suite("DispatchTracker — taking a dispatch without abandoning it")
struct DispatchTrackerTakeTests {

    /// `withdraw` exists for a send that FAILED and writes "send failed" into
    /// the ledger. A synthesised completion is the opposite: the work
    /// happened. It needs the entry out of the queue and the closure notified,
    /// with the correlation row left for `OutcomeCoordinator` to write once it
    /// has a card id to put in it.
    @Test("take removes the dispatch and returns it, without recording an abandonment")
    func takeReturnsWithoutAbandoning() {
        let tracker = DispatchTracker()
        var closed: [String] = []
        tracker.onClosed = { _, token in closed.append(token) }
        tracker.record(sessionID: "s1", brief: "b", token: "tok-1", transcriptOffset: 0)
        tracker.record(sessionID: "s1", brief: "c", token: "tok-2", transcriptOffset: 0)

        let taken = tracker.take(sessionID: "s1", token: "tok-1")
        #expect(taken?.brief == "b")
        #expect(closed == ["tok-1"])
        #expect(tracker.pending(for: "s1").map(\.token) == ["tok-2"],
                "one brief at a time is a queue policy, not an excuse to drop the others")
    }

    @Test("taking a token that was never recorded returns nothing and closes nothing")
    func takeUnknownToken() {
        let tracker = DispatchTracker()
        var closed = 0
        tracker.onClosed = { _, _ in closed += 1 }
        #expect(tracker.take(sessionID: "s1", token: "nope") == nil)
        #expect(closed == 0)
    }
}
