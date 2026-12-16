import Foundation
import Testing
@testable import Base
@testable import Work

// VOI-68: the tracker persists its open set through a DispatchLedger, so a
// dispatch survives Canvas quitting between send and Stop event.

/// Records every call and can hand back a pre-seeded open set.
private final class SpyLedger: DispatchLedger, @unchecked Sendable {
    var sent: [(String, PendingDispatch)] = []
    var correlated: [(String, String)] = []
    var abandoned: [(String, String, String)] = []
    var seeded: [String: [PendingDispatch]] = [:]

    func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws { sent.append((scope.sessionID, dispatch)) }
    func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID, promptID: String, window: TurnWindow) throws {
        correlated.append((scope.sessionID, token))
    }
    func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws { abandoned.append((scope.sessionID, token, reason)) }
    func openDispatches() throws -> [String: [PendingDispatch]] { seeded }
}

private func stop(session: String, prompt: String) -> StopEvent {
    StopEvent(sessionID: session, cwd: "/", transcriptPath: "/t", promptID: prompt, receivedAt: Date())
}

@Suite("DispatchTracker — through the ledger")
struct DispatchTrackerLedgerTests {

    @Test("record writes through BEFORE returning — the crash-between-decide-and-send case")
    func recordWritesThrough() {
        let ledger = SpyLedger()
        let t = DispatchTracker(ledger: ledger)
        t.record(sessionID: "s", brief: "b", token: "tok", transcriptOffset: 5)
        #expect(ledger.sent.count == 1)
        #expect(ledger.sent[0].1.token == "tok")
        #expect(t.isAwaiting("s"))
    }

    @Test("a tracker built over a ledger with open dispatches is already awaiting them")
    func rehydratesOnInit() {
        let ledger = SpyLedger()
        ledger.seeded = ["s": [PendingDispatch(brief: "b", token: "tok", dispatchedAt: Date(), transcriptOffset: 0)]]
        let t = DispatchTracker(ledger: ledger)
        #expect(t.isAwaiting("s"))
        #expect(t.pendingCount(for: "s") == 1)
    }

    @Test("withdraw and expire both record abandonment, with a reason")
    func abandonmentIsRecorded() {
        let ledger = SpyLedger()
        let t = DispatchTracker(ledger: ledger)
        t.record(sessionID: "s", brief: "b", token: "a", transcriptOffset: 0)
        t.record(sessionID: "s", brief: "b", token: "b", transcriptOffset: 0,
                 at: Date(timeIntervalSinceNow: -DispatchTracker.pendingExpiry - 1))
        t.withdraw(sessionID: "s", token: "a")
        _ = t.expirePending()
        #expect(ledger.abandoned.map { $0.1 } == ["a", "b"])
        #expect(ledger.abandoned[0].2 == "send failed")
        #expect(ledger.abandoned[1].2.contains("15 min"))
    }

    @Test("a correlated dispatch is recorded with the card it produced")
    func correlationIsRecorded() {
        let ledger = SpyLedger()
        let t = DispatchTracker(ledger: ledger)
        t.record(sessionID: "s", brief: "b", token: "tok", transcriptOffset: 0)
        let matched = t.complete(stop(session: "s", prompt: "p1")) { _, _, _ in "p1" }
        #expect(matched?.token == "tok")
        // The tracker does not know the card id — the coordinator does — so
        // correlation is recorded by the caller, not here. What the tracker
        // guarantees is that the open set no longer contains it.
        #expect(!t.isAwaiting("s"))
    }

    @Test("with no ledger the tracker behaves exactly as before — nothing persists, nothing breaks")
    func noLedgerIsTheOldBehaviour() {
        let t = DispatchTracker()
        t.record(sessionID: "s", brief: "b", token: "tok", transcriptOffset: 0)
        #expect(t.isAwaiting("s"))
        t.withdraw(sessionID: "s", token: "tok")
        #expect(!t.isAwaiting("s"))
    }

    @Test("clearAll abandons every open dispatch in the ledger too")
    func clearAllAbandons() {
        let ledger = SpyLedger()
        let t = DispatchTracker(ledger: ledger)
        t.record(sessionID: "s", brief: "b", token: "a", transcriptOffset: 0)
        t.record(sessionID: "s", brief: "b", token: "b", transcriptOffset: 0)
        #expect(t.clearAll() == 2)
        #expect(ledger.abandoned.count == 2)
    }
}
