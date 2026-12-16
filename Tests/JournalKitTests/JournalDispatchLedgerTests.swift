import Foundation
import Testing
import Base
import Work
@testable import JournalKit

// Kill Canvas mid-dispatch and the pending work is still known at next launch, through DispatchTracker over an on-disk journal.

@Suite("Journal as DispatchLedger — the pre-correlation gap, end to end")
struct JournalDispatchLedgerTests {

    private func onDisk() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID()).sqlite").path
    }

    @Test("a dispatch recorded before 'Canvas quit' is awaited by a tracker built after it")
    func survivesRelaunch() throws {
        let path = onDisk()
        do {
            let t = DispatchTracker(ledger: try Journal(path: path))
            t.record(sessionID: "s", brief: "fix the thing", token: "tok", transcriptOffset: 42)
        }   // ← Canvas quits here

        let t2 = DispatchTracker(ledger: try Journal(path: path))
        #expect(t2.isAwaiting("s"))
        #expect(t2.pendingCount(for: "s") == 1)
    }

    @Test("a correlated dispatch is NOT re-awaited after relaunch")
    func correlatedIsClosed() throws {
        let path = onDisk()
        let window = TurnWindow(transcriptPath: "/t", startOffset: 0, endOffset: 1, rootUUID: "r", promptID: "p")
        do {
            let j = try Journal(path: path)
            let t = DispatchTracker(ledger: j)
            t.record(sessionID: "s", brief: "b", token: "tok", transcriptOffset: 0)
            try j.recordCorrelated(.session(id: "s"), token: "tok", cardID: UUID(), promptID: "p", window: window)
        }
        #expect(!DispatchTracker(ledger: try Journal(path: path)).isAwaiting("s"))
    }

    @Test("an expired dispatch is NOT re-awaited after relaunch")
    func expiredIsClosed() throws {
        let path = onDisk()
        do {
            let t = DispatchTracker(ledger: try Journal(path: path))
            t.record(sessionID: "s", brief: "b", token: "tok", transcriptOffset: 0,
                     at: Date(timeIntervalSinceNow: -DispatchTracker.pendingExpiry - 60))
            _ = t.expirePending()
        }
        #expect(!DispatchTracker(ledger: try Journal(path: path)).isAwaiting("s"))
    }

    @Test("open dispatches rehydrate per session, oldest first, exactly as the dictionary held them")
    func rehydrationOrder() throws {
        let path = onDisk()
        do {
            let t = DispatchTracker(ledger: try Journal(path: path))
            t.record(sessionID: "a", brief: "1", token: "a1", transcriptOffset: 0)
            t.record(sessionID: "b", brief: "2", token: "b1", transcriptOffset: 0)
            t.record(sessionID: "a", brief: "3", token: "a2", transcriptOffset: 0)
        }
        let open = try Journal(path: path).openDispatches()
        #expect(open["a"]?.map(\.token) == ["a1", "a2"])
        #expect(open["b"]?.map(\.token) == ["b1"])
    }

    /// The row carries the board so a board-scoped transcript can show it.
    @Test("a dispatch sent from a board is written with the board on the row")
    func sentRowCarriesTheBoard() throws {
        let path = onDisk()
        let board = UUID()
        let j = try Journal(path: path)
        let t = DispatchTracker(ledger: j)
        t.record(sessionID: "s", boardID: board, brief: "b", token: "tok", transcriptOffset: 0)

        #expect(try j.events(boardID: board).count == 1)
        #expect(try j.transcript(.board(id: board, sessionID: "s")).count == 1)
    }

    /// Rows with no `boardID` must still rehydrate.
    @Test("a dispatch with no board still rehydrates, and comes back boardless")
    func boardlessRowsStillRehydrate() throws {
        let path = onDisk()
        do {
            let t = DispatchTracker(ledger: try Journal(path: path))
            t.record(sessionID: "s", brief: "b", token: "tok", transcriptOffset: 0)
        }
        let open = try Journal(path: path).openDispatches()
        #expect(open["s"]?.map(\.token) == ["tok"])
        #expect(open["s"]?.first?.boardID == nil)
    }

    @Test("a board's dispatch comes back from rehydration still knowing its board")
    func rehydrationKeepsTheBoard() throws {
        let path = onDisk()
        let board = UUID()
        do {
            let t = DispatchTracker(ledger: try Journal(path: path))
            t.record(sessionID: "s", boardID: board, brief: "b", token: "tok", transcriptOffset: 0)
        }
        // It must survive, or a post-relaunch abandonment would split one dispatch across two scopes.
        #expect(try Journal(path: path).openDispatches()["s"]?.first?.boardID == board)
    }
}
