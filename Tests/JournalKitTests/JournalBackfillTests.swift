import Foundation
import Testing
import Base
import Work
@testable import JournalKit

private let window = TurnWindow(transcriptPath: "/t", startOffset: 1, endOffset: 2, rootUUID: "r", promptID: "p")

private func digest() -> Digest {
    Digest(summary: "s", changes: ["c"], verification: "v", nextSteps: ["n"], blockers: ["b"],
           completionStatus: .completed, verificationStatus: .verifiedByEvidence, evidence: ["e"])
}

/// A legacy store with fixed contents, so the backfill runs without a JSON directory.
private struct FakeLegacy: OutcomeStore {
    let sessions: [String: [OutcomeCard]]
    func load(sessionID: String) throws -> [OutcomeCard] { sessions[sessionID] ?? [] }
    func loadRepairingInFlight(sessionID: String) throws -> [OutcomeCard] { sessions[sessionID] ?? [] }
    @discardableResult func purge(sessionID: String) throws -> Int { sessions[sessionID]?.count ?? 0 }
    func upsert(_ card: OutcomeCard) throws -> [OutcomeCard] { [] }
    func loadAll() throws -> ([String: [OutcomeCard]], [StoreError]) { (sessions, []) }
    func quarantine(sessionID: String) throws -> URL { URL(fileURLWithPath: "/dev/null") }
}

@Suite("JournalBackfill — cards that predate the ledger")
struct JournalBackfillTests {

    @Test("a ready card becomes started + digestReady, stamped with the card's own times")
    func readyCardBackfills() throws {
        let j = try Journal.inMemory()
        let stopped = Date(timeIntervalSince1970: 1_000), resolved = Date(timeIntervalSince1970: 1_030)
        let c = OutcomeCard(sessionID: "old", repoPath: "/r", sessionName: "n", briefExcerpt: "b", window: window,
                            dispatchedAt: stopped, stoppedAt: stopped, resolvedAt: resolved, state: .ready(digest()))
        let n = JournalBackfill.runIfNeeded(journal: j, legacy: FakeLegacy(sessions: ["old": [c]]))
        #expect(n == 1)
        let ev = try j.events(sessionID: "old")
        #expect(ev.map(\.kind.discriminator) == ["extractionStarted", "digestReady"])
        #expect(ev[1].at == resolved)
        // And the fold reproduces the original card exactly.
        #expect(try j.cards(sessionID: "old") == [c])
    }

    @Test("running twice migrates nothing the second time")
    func idempotent() throws {
        let j = try Journal.inMemory()
        let c = OutcomeCard(sessionID: "old", repoPath: "/r", sessionName: "n", briefExcerpt: "b", window: window,
                            dispatchedAt: Date(), stoppedAt: Date(), state: .ready(digest()))
        let legacy = FakeLegacy(sessions: ["old": [c]])
        #expect(JournalBackfill.runIfNeeded(journal: j, legacy: legacy) == 1)
        #expect(JournalBackfill.runIfNeeded(journal: j, legacy: legacy) == 0)
        #expect(try j.events(sessionID: "old").count == 2)
    }

    @Test("a card still .extracting at backfill is recorded as interrupted — the truth, not a live card")
    func extractingBecomesInterrupted() throws {
        let j = try Journal.inMemory()
        let c = OutcomeCard(sessionID: "old", repoPath: "/r", sessionName: "n", briefExcerpt: "b", window: window,
                            dispatchedAt: Date(), stoppedAt: Date())
        JournalBackfill.runIfNeeded(journal: j, legacy: FakeLegacy(sessions: ["old": [c]]))
        guard case .interrupted = try j.cards(sessionID: "old")[0].state else { Issue.record("expected interrupted"); return }
    }

    @Test("a session already in the ledger is never re-imported, even if the legacy store still has it")
    func skipsKnownSessions() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: "live", kind: .turn(speaker: .user, text: "x")))
        let c = OutcomeCard(sessionID: "live", repoPath: "/r", sessionName: "n", briefExcerpt: "b", window: window,
                            dispatchedAt: Date(), stoppedAt: Date(), state: .ready(digest()))
        #expect(JournalBackfill.runIfNeeded(journal: j, legacy: FakeLegacy(sessions: ["live": [c]])) == 0)
        #expect(try j.events(sessionID: "live").count == 1)
    }
}
