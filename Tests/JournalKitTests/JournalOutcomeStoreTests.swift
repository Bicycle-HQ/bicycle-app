import Foundation
import Testing
import Base
import Work
@testable import JournalKit

// Drives the adapter through the OutcomeStore protocol as the coordinator does and checks the ledger underneath.

private let window = TurnWindow(transcriptPath: "/t", startOffset: 1, endOffset: 2, rootUUID: "r", promptID: "p")

private func card(_ id: UUID = UUID(), session: String = "s", state: OutcomeCard.State = .extracting,
                  stoppedAt: Date = Date()) -> OutcomeCard {
    OutcomeCard(id: id, sessionID: session, repoPath: "/r", sessionName: "n", briefExcerpt: "b",
                window: window, dispatchedAt: stoppedAt, stoppedAt: stoppedAt, state: state)
}

private func digest() -> Digest {
    Digest(summary: "s", changes: ["c"], verification: "v", nextSteps: ["n"], blockers: ["b"],
           completionStatus: .completed, verificationStatus: .verifiedByEvidence, evidence: ["e"])
}

@Suite("JournalOutcomeStore — the OutcomeStore seam over the ledger")
struct JournalOutcomeStoreTests {

    @Test("upserting a new card appends exactly one extractionStarted")
    func newCardIsOneEvent() throws {
        let j = try Journal.inMemory(); let store = JournalOutcomeStore(journal: j)
        let c = card()
        try store.upsert(c)
        let kinds = try j.events(sessionID: "s").map(\.kind.discriminator)
        #expect(kinds == ["extractionStarted"])
        #expect(try store.load(sessionID: "s") == [c])
    }

    /// Production cards live in the journal, so a dispatch card's board must survive here for the launch replay.
    @Test("a card's boardID survives the ledger, and a card without one reads back without one")
    func boardIDSurvivesTheLedger() throws {
        let j = try Journal.inMemory(); let store = JournalOutcomeStore(journal: j)
        let board = UUID()
        var onBoard = OutcomeCard(sessionID: "s", repoPath: "/r", sessionName: "n", briefExcerpt: "b",
                                  window: window, dispatchedAt: Date(), stoppedAt: Date(), boardID: board)
        try store.upsert(onBoard)
        onBoard.state = .ready(digest())
        try store.upsert(onBoard)
        let plain = card(stoppedAt: Date().addingTimeInterval(-60))
        try store.upsert(plain)

        let loaded = try store.load(sessionID: "s")
        #expect(loaded.first { $0.id == onBoard.id }?.boardID == board)
        #expect(loaded.first { $0.id == plain.id }?.boardID == nil)
        let events = try j.events(sessionID: "s")
        #expect(events.filter { $0.boardID == board }.map(\.kind.discriminator) == ["extractionStarted", "digestReady"],
                "every row of the board's card carries the board")
        #expect(events.filter { $0.boardID == nil }.count == 1)
    }

    @Test("upserting the SAME card again appends nothing — the ledger is not a log of calls")
    func unchangedCardAppendsNothing() throws {
        let j = try Journal.inMemory(); let store = JournalOutcomeStore(journal: j)
        let c = card()
        try store.upsert(c)
        try store.upsert(c)
        #expect(try j.events(sessionID: "s").count == 1)
    }

    @Test("a state change appends only the transition")
    func stateChangeIsOneEvent() throws {
        let j = try Journal.inMemory(); let store = JournalOutcomeStore(journal: j)
        var c = card()
        try store.upsert(c)
        c.state = .ready(digest())
        try store.upsert(c)
        let kinds = try j.events(sessionID: "s").map(\.kind.discriminator)
        #expect(kinds == ["extractionStarted", "digestReady"])
        guard case .ready = try store.load(sessionID: "s")[0].state else { Issue.record("not ready"); return }
    }

    @Test("facts stamps append their own events, once")
    func factsStampsAppend() throws {
        let j = try Journal.inMemory(); let store = JournalOutcomeStore(journal: j)
        var c = card(state: .ready(digest()))
        try store.upsert(c)
        c.factsRecordedAt = Date()
        try store.upsert(c)
        try store.upsert(c)   // idempotent
        let kinds = try j.events(sessionID: "s").map(\.kind.discriminator)
        #expect(kinds == ["extractionStarted", "digestReady", "factsRecorded"])
        #expect(try store.load(sessionID: "s")[0].factsRecordedAt != nil)
    }

    @Test("loadRepairingInFlight repairs by APPEND and returns the repaired list")
    func repairThroughSeam() throws {
        let j = try Journal.inMemory(); let store = JournalOutcomeStore(journal: j)
        try store.upsert(card())
        let repaired = try store.loadRepairingInFlight(sessionID: "s")
        #expect(repaired[0].state == .interrupted("Bicycle quit before this finished"))
        #expect(try j.events(sessionID: "s").count == 2)
    }

    @Test("loadAll enumerates every session and reports quarantined rows as StoreErrors")
    func loadAllReportsQuarantine() throws {
        let j = try Journal.inMemory(); let store = JournalOutcomeStore(journal: j)
        try store.upsert(card(session: "a"))
        try store.upsert(card(session: "b"))
        try j.corruptLastRowForTesting()
        let (sessions, errors) = try store.loadAll()
        #expect(sessions.keys.sorted() == ["a"])          // b's only event is corrupt → no card
        #expect(errors.count == 1)
        if case let .unreadable(sid, _) = errors[0] { #expect(sid == "b") } else { Issue.record("wrong error kind") }
    }

    @Test("retry: a card reset to .extracting records a fresh start on the same id")
    func retryIsFreshStart() throws {
        let j = try Journal.inMemory(); let store = JournalOutcomeStore(journal: j)
        var c = card(state: .failed(.binaryNotFound))
        try store.upsert(c)
        c.state = .extracting
        try store.upsert(c)
        let kinds = try j.events(sessionID: "s").map(\.kind.discriminator)
        #expect(kinds == ["extractionStarted", "extractionFailed", "extractionStarted"])
        #expect(try store.load(sessionID: "s")[0].state == .extracting)
    }
}
