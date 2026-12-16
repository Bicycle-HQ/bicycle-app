import Foundation
import Testing
import Base
@testable import JournalKit

// The ledger carries and reads back the canvas object and comprehension-signal event kinds without disturbing older kinds.

private let session = "sess-1"

private let window = TurnWindow(transcriptPath: "/t", startOffset: 1, endOffset: 2, rootUUID: "r", promptID: "p")

private func digest(_ summary: String = "did the thing") -> Digest {
    Digest(summary: summary, changes: ["x"], verification: "ran tests", nextSteps: ["none"],
           blockers: ["none"], completionStatus: .completed, verificationStatus: .verifiedByEvidence,
           evidence: ["ran tests"], evidenceUnverified: [], metadataOps: [], metadataOpIssues: [])
}

private func payload(id: String = "obj-1", rev: Int = 1) -> CanvasEventPayload {
    CanvasEventPayload(objectID: id, objectJSON: #"{"kind":"note","text":"hi"}"#, revision: rev, author: "agent-1")
}

@Suite("JournalEvent — canvas object and comprehension-signal kinds (VOI-51 B1)")
struct JournalCanvasEventTests {

    @Test("the four new kinds round-trip through the ledger")
    func newKindsRoundTrip() throws {
        let j = try Journal.inMemory()
        let kinds: [JournalEvent.Kind] = [
            .canvasObjectCreated(payload(id: "obj-1", rev: 1)),
            .canvasObjectUpdated(payload(id: "obj-1", rev: 2)),
            .canvasObjectDeleted(payload(id: "obj-1", rev: 3)),
            .comprehensionSignal(anchorKind: "card", anchorID: "obj-1", signalCase: "understood", detail: "looks right"),
            .comprehensionSignal(anchorKind: "card", anchorID: "obj-2", signalCase: "confused", detail: nil),
        ]
        for k in kinds { try j.append(JournalEvent(sessionID: session, kind: k)) }
        #expect(try j.events(sessionID: session).map(\.kind) == kinds)
    }

    @Test("boardID is carried on the new kinds exactly as it is on existing kinds")
    func boardIDCarried() throws {
        let j = try Journal.inMemory()
        let board = UUID()
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .canvasObjectCreated(payload())))
        try j.append(JournalEvent(sessionID: session, boardID: board,
                                  kind: .comprehensionSignal(anchorKind: "card", anchorID: "obj-1",
                                                             signalCase: "understood", detail: nil)))
        let onBoard = try j.events(boardID: board)
        #expect(onBoard.count == 2)
        #expect(onBoard.allSatisfy { $0.boardID == board })
    }

    @Test("a journal holding only pre-change kinds, built with the public API, decodes in full — zero quarantined rows")
    func preChangeJournalStillDecodesInFull() throws {
        let j = try Journal.inMemory()
        let card = UUID()
        let runID = UUID()
        let board = UUID()

        // Every older kind, through the public entry points, on a fresh journal.
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .dispatchSent(token: "t", brief: "b", transcriptOffset: 0)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .correlated(token: "t", cardID: card, promptID: "p", window: window)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .dispatchAbandoned(token: "t2", reason: "expired")))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .extractionStarted(
            cardID: card, repoPath: "/r", sessionName: "n", briefExcerpt: "e", window: window,
            dispatchedAt: Date(), stoppedAt: Date())))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .digestReady(cardID: card, digest: digest(), truncated: false)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .extractionFailed(cardID: card, failure: .binaryNotFound)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .extractionInterrupted(cardID: card, reason: "quit")))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .factsRecorded(cardID: card)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .factsAbandoned(cardID: card)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .turn(speaker: .user, text: "hi")))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .turn(speaker: .canvas, text: "hello")))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .conversationEnded(by: .canvas)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .conversationSummary(
            ConversationSummary(text: "summary", coversThroughEventID: 1))))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .lookupStarted(
            runID: runID, brief: "b", cwd: "/cwd", parentSessionID: session, verb: .claude)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .lookupAnswered(
            runID: runID, spoken: "spoken", detail: "detail", costUSD: 0.01)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .lookupFailed(runID: runID, reason: "died")))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .lookupCancelled(runID: runID)))
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .quarantined(originalID: 99, cardID: card, detail: "bad")))

        let appended = try j.events(sessionID: session)
        #expect(appended.count == 18)
        // Every row reads back as written; none became `.quarantined`.
        let synthesizedQuarantine = appended.filter {
            if case let .quarantined(originalID, _, _) = $0.kind { return originalID != 99 }
            return false
        }
        #expect(synthesizedQuarantine.isEmpty)
        #expect(try j.quarantined(sessionID: session).count == 1)   // only the one written on purpose
        #expect(try j.cards(sessionID: session).count == 1)          // the fold still runs without throwing
    }

    // The quarantine path also covers a new kind.
    @Test("a corrupted row of a NEW kind is quarantined the same way an old kind's is")
    func newKindCorruptionIsQuarantinedTheSameWay() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: session, kind: .turn(speaker: .user, text: "readable")))
        try j.append(JournalEvent(sessionID: session, kind: .canvasObjectCreated(payload())))
        try j.corruptLastRowForTesting()
        let events = try j.events(sessionID: session)
        #expect(events.count == 2)
        guard case .quarantined = events[1].kind else {
            Issue.record("expected the corrupted canvasObjectCreated row to quarantine, got \(events[1].kind)")
            return
        }
        #expect(try j.quarantined(sessionID: session).count == 1)
    }
}
