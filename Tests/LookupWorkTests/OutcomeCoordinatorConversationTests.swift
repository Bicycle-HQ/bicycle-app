import Foundation
import Testing
@testable import Base
@testable import Work

/// The agent's reply reaching the conversation ledger at correlation
/// (2026-08-31).
///
/// The Stop event has always carried `last_assistant_message` — the fact
/// store's typed tier reads it — and the conversation never did. So a board's
/// transcript could show that a brief was sent and that it finished, and
/// nothing about what came back, and the voice loop could not be asked "what
/// did it answer?" about work it had itself dispatched.
///
/// The recording sits in `OutcomeCoordinator.begin`, immediately BEFORE
/// `DispatchLedger.recordCorrelated`, so the fold reads reply-then-closed
/// rather than closed-then-reply. Doing it from `SessionManager`'s
/// `onCorrelated` callback instead would have been the wrong side of that
/// line: `onCorrelated` fires after the correlation row is already written.
@MainActor
@Suite("The agent's reply is recorded at correlation")
struct OutcomeCoordinatorConversationTests {

    /// Captures what reached the ledger, and in which order relative to the
    /// dispatch ledger's own rows.
    private final class RecordingLedger: ConversationLedger, DispatchLedger, @unchecked Sendable {
        struct Turn: Equatable {
            let scope: ConversationScope
            let speaker: JournalEvent.Speaker
            let text: String
        }

        private let lock = NSLock()
        private var _turns: [Turn] = []
        private var _order: [String] = []

        var turns: [Turn] { lock.withLock { _turns } }
        var order: [String] { lock.withLock { _order } }

        func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {
            lock.withLock {
                _turns.append(Turn(scope: scope, speaker: speaker, text: text))
                _order.append("turn")
            }
        }

        func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}
        func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] { [] }
        func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] { [] }
        func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? { nil }
        func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {}
        func unsummarisedTokens(_ scope: ConversationScope) throws -> Int { 0 }

        func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws {
            lock.withLock { _order.append("sent") }
        }

        func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID,
                              promptID: String, window: TurnWindow) throws {
            lock.withLock { _order.append("correlated") }
        }

        func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws {
            lock.withLock { _order.append("abandoned") }
        }

        func openDispatches() throws -> [String: [PendingDispatch]] { [:] }
    }

    private static func tempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("outcomeconv-\(UUID().uuidString)", isDirectory: true)
    }

    private func run(
        boardID: UUID?,
        lastAssistantMessage: String?,
        _ body: (RecordingLedger) -> Void
    ) throws {
        let directory = Self.tempDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let ledger = RecordingLedger()
        let tracker = DispatchTracker(ledger: ledger)
        let coordinator = OutcomeCoordinator(
            tracker: tracker,
            store: CanvasStore(directory: directory),
            extractor: { _ in .failure(.binaryNotFound) }
        )
        coordinator.dispatchLedger = ledger
        coordinator.conversationLedger = ledger

        tracker.record(sessionID: "s1", boardID: boardID, brief: "Hi", token: "tok", transcriptOffset: 0)
        let event = StopEvent(
            sessionID: "s1", cwd: "/repo",
            transcriptPath: directory.appendingPathComponent("nope.jsonl").path,
            promptID: "p1", receivedAt: Date(),
            lastAssistantMessage: lastAssistantMessage
        )
        coordinator.handle(event, promptIDForToken: { _, _, _ in "p1" })
        body(ledger)
    }

    @Test("the reply is recorded on the dispatch's own scope, before the correlation row")
    func replyRecordedOnBoardScopeBeforeCorrelation() throws {
        let board = UUID()
        try run(boardID: board, lastAssistantMessage: "Hi! What can I do for you?") { ledger in
            #expect(ledger.turns == [.init(scope: .board(id: board, sessionID: "s1"),
                                           speaker: .agent,
                                           text: "Hi! What can I do for you?")],
                    "a board's dispatch must be remembered against the board, or its two halves land elsewhere")
            #expect(ledger.order == ["sent", "turn", "correlated"],
                    "reply then closed — the order a person reads it in")
        }
    }

    @Test("a boardless dispatch is recorded against the session")
    func replyRecordedOnSessionScope() throws {
        try run(boardID: nil, lastAssistantMessage: "done") { ledger in
            #expect(ledger.turns.first?.scope == .session(id: "s1"))
        }
    }

    @Test("a long reply is capped rather than pasted whole into the conversation")
    func longReplyIsCapped() throws {
        // The event's own cap is 8,000 characters; a conversation turn is
        // read back into a model's context on resume, so it takes a tighter
        // one of its own.
        let long = String(repeating: "x", count: 6_000)
        try run(boardID: nil, lastAssistantMessage: long) { ledger in
            #expect(ledger.turns.first?.text.count == OutcomeCoordinator.maxRecordedReplyCharacters)
        }
    }

    @Test("no message, or an empty one, records no turn at all")
    func emptyRepliesAreSkipped() throws {
        try run(boardID: nil, lastAssistantMessage: nil) { ledger in
            #expect(ledger.turns.isEmpty)
            #expect(ledger.order == ["sent", "correlated"])
        }
        try run(boardID: nil, lastAssistantMessage: "   \n ") { ledger in
            #expect(ledger.turns.isEmpty, "whitespace is not something the agent said")
        }
    }
}
