import Foundation
import Testing
import Base
@testable import JournalKit

// The ledger. Every test opens an in-memory database.

private let session = "sess-1"

private func digest(_ summary: String = "did the thing") -> Digest {
    Digest(summary: summary, changes: ["x"], verification: "ran tests", nextSteps: ["none"],
           blockers: ["none"], completionStatus: .completed, verificationStatus: .verifiedByEvidence,
           evidence: ["ran tests"], evidenceUnverified: [], metadataOps: [], metadataOpIssues: [])
}

private let window = TurnWindow(transcriptPath: "/t", startOffset: 1, endOffset: 2, rootUUID: "r", promptID: "p")

private func started(_ id: UUID, at: Date = Date(), name: String = "s") -> JournalEvent {
    JournalEvent(at: at, sessionID: session, kind: .extractionStarted(
        cardID: id, repoPath: "/repo", sessionName: name,
        briefExcerpt: "brief", window: window, dispatchedAt: at, stoppedAt: at))
}

@Suite("Journal — append and read")
struct JournalAppendTests {

    @Test("an appended event comes back with an id, in order")
    func appendAssignsIDs() throws {
        let j = try Journal.inMemory()
        let a = try j.append(JournalEvent(sessionID: session, kind: .turn(speaker: .user, text: "hi")))
        let b = try j.append(JournalEvent(sessionID: session, kind: .turn(speaker: .canvas, text: "hello")))
        #expect(a.id != nil && b.id != nil && a.id! < b.id!)
        #expect(try j.events(sessionID: session).map(\.kind) == [a.kind, b.kind])
    }

    @Test("events are scoped to their session")
    func scopedToSession() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: session, kind: .turn(speaker: .user, text: "mine")))
        try j.append(JournalEvent(sessionID: "other", kind: .turn(speaker: .user, text: "theirs")))
        #expect(try j.events(sessionID: session).count == 1)
        #expect(try j.events(sessionID: "other").count == 1)
        #expect(try j.sessionIDs() == ["other", session])
    }

    @Test("a board can span sessions — its events are one query, not a session filter")
    func boardSpansSessions() throws {
        let j = try Journal.inMemory()
        let board = UUID()
        try j.append(JournalEvent(sessionID: "s1", boardID: board, kind: .turn(speaker: .user, text: "a")))
        try j.append(JournalEvent(sessionID: "s2", boardID: board, kind: .turn(speaker: .user, text: "b")))
        try j.append(JournalEvent(sessionID: "s1", kind: .turn(speaker: .user, text: "no board")))
        #expect(try j.events(boardID: board).map(\.sessionID) == ["s1", "s2"])
        #expect(try j.events(sessionID: "s1").count == 2)
    }

    @Test("every event kind survives a round trip — a Codable enum breaks per case")
    func everyKindRoundTrips() throws {
        let j = try Journal.inMemory()
        let card = UUID()
        let kinds: [JournalEvent.Kind] = [
            .dispatchSent(token: "t", brief: "b", transcriptOffset: 9),
            .correlated(token: "t", cardID: card, promptID: "p", window: window),
            .dispatchAbandoned(token: "t", reason: "expired"),
            .extractionStarted(cardID: card, repoPath: "/r", sessionName: "n", briefExcerpt: "e", window: window, dispatchedAt: Date(), stoppedAt: Date()),
            .digestReady(cardID: card, digest: digest(), truncated: false),
            .extractionFailed(cardID: card, failure: .binaryNotFound),
            .extractionInterrupted(cardID: card, reason: "quit"),
            .factsRecorded(cardID: card),
            .factsAbandoned(cardID: card),
            .turn(speaker: .agent, text: "x"),
            .conversationEnded(by: .canvas),
            .quarantined(originalID: 7, cardID: card, detail: "bad"),
            // `runID` is optional, so both shapes are pinned.
            .guess(islandID: "island-1", statementID: "ask", question: "What share?",
                   choice: "About 1 in 2", correct: false, runID: card),
            .guess(islandID: "island-2", statementID: "rv", question: "How long?",
                   choice: "300 ms", correct: true, runID: nil),
        ]
        for k in kinds { try j.append(JournalEvent(sessionID: session, kind: k)) }
        #expect(try j.events(sessionID: session).map(\.kind) == kinds)
    }
}

@Suite("Journal — the cards view")
struct JournalCardsViewTests {

    @Test("extractionStarted → digestReady folds to a ready card")
    func foldsToReady() throws {
        let j = try Journal.inMemory()
        let id = UUID()
        try j.append(started(id))
        try j.append(JournalEvent(sessionID: session, kind: .digestReady(cardID: id, digest: digest(), truncated: false)))
        let cards = try j.cards(sessionID: session)
        #expect(cards.count == 1)
        guard case let .ready(d) = cards[0].state else { Issue.record("expected .ready"); return }
        #expect(d.summary == "did the thing")
        #expect(cards[0].resolvedAt != nil)
    }

    @Test("a started card with no terminal event is still .extracting — the truth, not a guess")
    func inFlightStaysExtracting() throws {
        let j = try Journal.inMemory()
        let id = UUID()
        try j.append(started(id))
        #expect(try j.cards(sessionID: session)[0].state == .extracting)
    }

    @Test("launch repair is an APPEND, not a rewrite: interrupted supersedes extracting")
    func repairIsAppend() throws {
        let j = try Journal.inMemory()
        let id = UUID()
        try j.append(started(id))
        try j.repairInFlight(sessionID: session, reason: "Canvas quit before this finished")
        #expect(try j.cards(sessionID: session)[0].state == .interrupted("Canvas quit before this finished"))
        // And the history is intact — both events are still there.
        #expect(try j.events(sessionID: session).count == 2)
    }

    @Test("repair does not touch a card that already reached a terminal state")
    func repairSkipsTerminal() throws {
        let j = try Journal.inMemory()
        let id = UUID()
        try j.append(started(id))
        try j.append(JournalEvent(sessionID: session, kind: .digestReady(cardID: id, digest: digest(), truncated: false)))
        try j.repairInFlight(sessionID: session, reason: "quit")
        guard case .ready = try j.cards(sessionID: session)[0].state else { Issue.record("repair clobbered a ready card"); return }
        #expect(try j.events(sessionID: session).count == 2)
    }

    @Test("cards come back newest-first with the SAME tie-break the old store used")
    func orderingMatchesOldStore() throws {
        // CanvasStore.newerFirst: stoppedAt desc, then id.uuidString desc. factsAbandoned depends on it.
        let j = try Journal.inMemory()
        let t = Date(timeIntervalSince1970: 1_000)
        let a = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000000")!
        let b = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000000")!
        try j.append(started(a, at: t))
        try j.append(started(b, at: t))
        let ids = try j.cards(sessionID: session).map(\.id)
        #expect(ids == [b, a])
    }

    @Test("factsRecorded and factsAbandoned stamp the card")
    func factsStamps() throws {
        let j = try Journal.inMemory()
        let a = UUID(), b = UUID()
        try j.append(started(a)); try j.append(started(b))
        try j.append(JournalEvent(sessionID: session, kind: .factsRecorded(cardID: a)))
        try j.append(JournalEvent(sessionID: session, kind: .factsAbandoned(cardID: b)))
        let byID = Dictionary(uniqueKeysWithValues: try j.cards(sessionID: session).map { ($0.id, $0) })
        #expect(byID[a]?.factsRecordedAt != nil && byID[a]?.factsAbandonedAt == nil)
        #expect(byID[b]?.factsAbandonedAt != nil && byID[b]?.factsRecordedAt == nil)
    }
}

@Suite("Journal — open dispatches view")
struct JournalDispatchViewTests {

    @Test("a sent dispatch is open until correlated or abandoned")
    func openUntilResolved() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: session, kind: .dispatchSent(token: "t1", brief: "b", transcriptOffset: 0)))
        try j.append(JournalEvent(sessionID: session, kind: .dispatchSent(token: "t2", brief: "b", transcriptOffset: 0)))
        #expect(try j.openDispatches(sessionID: session).map(\.token) == ["t1", "t2"])
        try j.append(JournalEvent(sessionID: session, kind: .dispatchAbandoned(token: "t1", reason: "expired")))
        #expect(try j.openDispatches(sessionID: session).map(\.token) == ["t2"])
    }

    @Test("the pre-correlation gap is closed: a dispatch survives reopening the database")
    func survivesReopen() throws {
        // The pending set must survive a quit.
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("j-\(UUID()).sqlite").path
        do {
            let j = try Journal(path: path)
            try j.append(JournalEvent(sessionID: session, kind: .dispatchSent(token: "t", brief: "b", transcriptOffset: 0)))
        }
        let reopened = try Journal(path: path)
        #expect(try reopened.openDispatches(sessionID: session).map(\.token) == ["t"])
    }
}

@Suite("Journal — integrity")
struct JournalIntegrityTests {

    @Test("a corrupt terminal event is quarantined; the card survives and is marked degraded")
    func corruptTerminalEventIsQuarantined() throws {
        let j = try Journal.inMemory()
        let id = UUID()
        try j.append(started(id))
        try j.append(JournalEvent(sessionID: session, kind: .digestReady(cardID: id, digest: digest(), truncated: false)))
        try j.corruptLastRowForTesting()
        let cards = try j.cards(sessionID: session)
        // An unreadable terminal event reads as still extracting; isDegraded tells the UI not to trust it.
        #expect(cards.count == 1)
        #expect(cards[0].state == .extracting)
        #expect(try j.quarantined(sessionID: session).count == 1)
        #expect(try j.isDegraded(cardID: id, sessionID: session))
    }

    @Test("a corrupt START event means no card — and the quarantine still names it")
    func corruptStartEventLeavesNoCard() throws {
        let j = try Journal.inMemory()
        let id = UUID()
        try j.append(started(id))
        try j.corruptLastRowForTesting()
        // Nothing to fold a card from. Absence is honest; inventing one is not.
        #expect(try j.cards(sessionID: session).isEmpty)
        #expect(try j.quarantined(sessionID: session).count == 1)
        #expect(try j.isDegraded(cardID: id, sessionID: session))
    }

    @Test("two concurrent appends both land — race them")
    func concurrentAppends() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("j-\(UUID()).sqlite").path
        let j = try Journal(path: path)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    _ = try? j.append(JournalEvent(sessionID: session, kind: .turn(speaker: .user, text: "\(i)")))
                }
            }
        }
        #expect(try j.events(sessionID: session).count == 50)
    }
}
