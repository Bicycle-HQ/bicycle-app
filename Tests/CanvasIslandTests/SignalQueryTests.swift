import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase

// VOI-54, VOI-79: a comprehension signal anchors on the document it is
// about (an island id) or, for a block-level question, on the block within
// that document — not on the free-text question, which made three
// follow-ups about one document into three unrelated anchors. This file
// pins the round trip through `EvidenceBundle.Anchor.journalKind`/
// `journalID` and `init(kind:id:)`, the encoding `SignalLedger` writes and
// reads back.

/// A minimal, purely in-memory `SignalEventStore` — the same shape as
/// `CanvasIntegrationTests`' `InMemoryJournal`, reproduced here rather than
/// shared because that type is `private` to its own file and this suite
/// needs neither `events(sessionID:)` nor the rest of that test's harness.
private final class FakeSignalStore: SignalEventStore, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [JournalEvent] = []
    private var nextID: Int64 = 1

    @discardableResult
    func append(_ event: JournalEvent) throws -> JournalEvent {
        lock.lock(); defer { lock.unlock() }
        var recorded = event
        recorded.id = nextID
        nextID += 1
        rows.append(recorded)
        return recorded
    }

    func events(boardID: UUID) throws -> [JournalEvent] {
        lock.lock(); defer { lock.unlock() }
        return rows.filter { $0.boardID == boardID }
    }

    /// VOI-54's cross-board read, the same contract `Journal.signals` keeps:
    /// one repository's comprehension signals of one anchor kind, newest
    /// first, at most `limit` of them.
    func signals(anchorKind: String, repoPath: String, limit: Int) throws -> [JournalEvent] {
        lock.lock(); defer { lock.unlock() }
        return Array(rows.reversed().filter { event in
            guard case let .comprehensionSignal(kind, _, _, _, path) = event.kind else { return false }
            return kind == anchorKind && path == repoPath
        }.prefix(limit))
    }
}

@Suite("SignalQuery — document and block anchors (VOI-54, VOI-79)")
struct SignalQueryTests {

    @Test("a document anchor round-trips through the ledger")
    func documentAnchorRoundTrips() throws {
        let store = FakeSignalStore()
        let ledger = SignalLedger(store: store)
        let board = UUID()
        try ledger.record(.chose(option: "Why start cold?", because: nil),
                           anchor: .document(islandID: "island-1"), boardID: board)

        let signals = try ledger.signals(anchor: .document(islandID: "island-1"), boardID: board)
        #expect(signals.count == 1)
        #expect(signals.first?.anchor == .document(islandID: "island-1"))
        #expect(signals.first?.outcome == .known(.chose(option: "Why start cold?", because: nil)))
    }

    @Test("a block anchor round-trips, encoded on the journal row as islandID#blockID")
    func blockAnchorRoundTrips() throws {
        let store = FakeSignalStore()
        let ledger = SignalLedger(store: store)
        let board = UUID()
        try ledger.record(.askedAbout(location: "Why is VOI-82 still in review?"),
                           anchor: .block(islandID: "island-1", blockID: "s2"), boardID: board)

        let signals = try ledger.signals(anchor: .block(islandID: "island-1", blockID: "s2"), boardID: board)
        #expect(signals.count == 1)
        #expect(signals.first?.anchor == .block(islandID: "island-1", blockID: "s2"))
        #expect(signals.first?.outcome == .known(.askedAbout(location: "Why is VOI-82 still in review?")))

        let raw = try store.events(boardID: board)
        guard case let .comprehensionSignal(anchorKind, anchorID, _, _, _) = raw.first?.kind else {
            Issue.record("expected a comprehensionSignal event")
            return
        }
        #expect(anchorKind == "block")
        #expect(anchorID == "island-1#s2")
    }

    @Test("a pre-existing topic row still decodes")
    func topicRowStillDecodes() throws {
        let store = FakeSignalStore()
        let ledger = SignalLedger(store: store)
        let board = UUID()
        try store.append(JournalEvent(
            sessionID: board.uuidString, boardID: board,
            kind: .comprehensionSignal(anchorKind: "topic", anchorID: "CRDTs",
                                       signalCase: "corrected",
                                       detail: "{\"what\":\"the diagram's arrow\"}")
        ))

        let signals = try ledger.signals(case: .corrected, boardID: board)
        #expect(signals.count == 1)
        #expect(signals.first?.anchor == .topic("CRDTs"))
    }

    @Test("a block row with no # decodes as .document")
    func blockRowWithNoHashDecodesAsDocument() throws {
        let store = FakeSignalStore()
        let ledger = SignalLedger(store: store)
        let board = UUID()
        try store.append(JournalEvent(
            sessionID: board.uuidString, boardID: board,
            kind: .comprehensionSignal(anchorKind: "block", anchorID: "island-1",
                                       signalCase: "chose",
                                       detail: "{\"option\":\"Why start cold?\"}")
        ))

        let signals = try ledger.signals(case: .chose, boardID: board)
        #expect(signals.count == 1)
        #expect(signals.first?.anchor == .document(islandID: "island-1"))
    }
}


// VOI-137: the guess the reader committed to, and the prior the comprehension
// check reads back off it.
//
// A guess is not a comprehension signal — it is not a reaction to something
// shown, it is an answer the person gave before they were shown anything —
// so it is its own journal kind rather than a fifth `signalCase`. It rides
// this ledger because this ledger is already the one thing in `CanvasCore`
// that can write a row without naming `Journal`.
@Suite("SignalLedger — committed guesses (VOI-137)")
struct GuessLedgerTests {

    @Test("a committed guess round-trips as the check's prior")
    func guessRoundTrips() throws {
        let store = FakeSignalStore()
        let ledger = SignalLedger(store: store)
        let board = UUID()
        let run = UUID()
        try ledger.recordGuess(IslandGuess(statementID: "ask", choice: "About 1 in 2", correct: false),
                               question: "What share actually has it?",
                               islandID: "island-1", runID: run, boardID: board)

        let prior = try ledger.latestGuess(boardID: board)
        #expect(prior == ComprehensionCheck.Prior(question: "What share actually has it?",
                                                  choice: "About 1 in 2", correct: false))
    }

    /// Newest wins. A person who answered one reveal and then another is
    /// carrying the second answer, not the first.
    @Test("the most recent guess is the prior")
    func latestGuessWins() throws {
        let store = FakeSignalStore()
        let ledger = SignalLedger(store: store)
        let board = UUID()
        try ledger.recordGuess(IslandGuess(statementID: "a", choice: "first", correct: false),
                               question: "One?", islandID: "i1", runID: nil, boardID: board)
        try ledger.recordGuess(IslandGuess(statementID: "b", choice: "second", correct: true),
                               question: "Two?", islandID: "i2", runID: nil, boardID: board)

        #expect(try ledger.latestGuess(boardID: board)
                == ComprehensionCheck.Prior(question: "Two?", choice: "second", correct: true))
    }

    @Test("a board nobody has guessed on has no prior")
    func noGuessNoPrior() throws {
        let ledger = SignalLedger(store: FakeSignalStore())
        #expect(try ledger.latestGuess(boardID: UUID()) == nil)
    }

    /// One board's guess is not another board's prior — the row is read back
    /// through `events(boardID:)`, the same axis every other query here uses.
    @Test("a guess on another board is not this board's prior")
    func guessesDoNotCrossBoards() throws {
        let store = FakeSignalStore()
        let ledger = SignalLedger(store: store)
        try ledger.recordGuess(IslandGuess(statementID: "a", choice: "x", correct: true),
                               question: "Q?", islandID: "i", runID: nil, boardID: UUID())
        #expect(try ledger.latestGuess(boardID: UUID()) == nil)
    }
}
