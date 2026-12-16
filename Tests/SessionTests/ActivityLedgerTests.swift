import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Stage
@testable import Work

// VOI-28 — the owner's ruling of 2026-09-07: "Everything that has been
// dispatched should be shown in activity."
//
// `ActivityLedger` is the model behind that: one list, both kinds of run
// (look-ups and dispatched briefs), for the life of the launch. It is
// deliberately NOT the live view of one run — that is the working island —
// so nothing here asserts about step-by-step feed lines. What it asserts is
// that a run stays FINDABLE: after it finishes, after its five-minute live
// feed is swept, and after someone deletes its island.

// MARK: - Fixtures

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private func lookupRun(
    id: UUID = UUID(),
    brief: String = "why does the lookup lane fork?",
    startedAt: Date = epoch,
    state: WorkRun.State = .running,
    finishedAt: Date? = nil,
    scope: ConversationScope = .session(id: "sess-1")
) -> WorkRun {
    WorkRun(
        id: id, brief: brief, cwd: "/repo", parentSessionID: nil, verb: .claude,
        scope: scope, startedAt: startedAt, state: state, finishedAt: finishedAt
    )
}

@MainActor
private final class EventLog {
    private(set) var collected: [JournalEvent] = []
    func append(_ event: JournalEvent) { collected.append(event) }
}

private final class NeverFiresClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func makeCoordinator(boardID: UUID) -> BoardCanvasCoordinator {
    let log = EventLog()
    return BoardCanvasCoordinator(
        boardID: boardID,
        sessionID: "sess-1",
        events: [],
        appendEvent: { log.append($0) },
        narrationSink: { _ in },
        sendToPage: { _, _ in },
        clock: NeverFiresClock()
    )
}

@Suite("ActivityLedger")
@MainActor
struct ActivityLedgerTests {

    // MARK: - One list, both shapes

    @Test("a look-up and a dispatched brief land in one list, newest first")
    func mergesBothKindsNewestFirst() {
        let ledger = ActivityLedger()
        ledger.record(sessionID: "sess-1", token: "tok-old", brief: "ship the thing",
                      at: epoch)
        ledger.record(sessionID: "sess-1", token: "tok-new", brief: "and then this",
                      at: epoch.addingTimeInterval(120))

        let lookup = lookupRun(brief: "why does it start cold?",
                               startedAt: epoch.addingTimeInterval(60))

        let entries = ledger.entries(inSession: "sess-1", lookups: [lookup])

        #expect(entries.count == 3)
        #expect(entries.map(\.brief) == ["and then this", "why does it start cold?", "ship the thing"])
    }

    @Test("each entry keeps its own shape rather than flattening to a common row")
    func keepsEachShape() {
        let ledger = ActivityLedger()
        ledger.record(sessionID: "sess-1", token: "tok", brief: "ship it", at: epoch)
        let lookup = lookupRun(startedAt: epoch.addingTimeInterval(1))

        let entries = ledger.entries(inSession: "sess-1", lookups: [lookup])
        guard case let .lookup(run) = entries[0] else {
            Issue.record("first entry should be the look-up")
            return
        }
        guard case let .dispatch(record) = entries[1] else {
            Issue.record("second entry should be the dispatch")
            return
        }
        #expect(run.verb == .claude)
        #expect(record.token == "tok")
    }

    @Test("only this session's runs are listed")
    func scopedToOneSession() {
        let ledger = ActivityLedger()
        ledger.record(sessionID: "sess-1", token: "mine", brief: "mine", at: epoch)
        ledger.record(sessionID: "sess-2", token: "theirs", brief: "theirs", at: epoch)

        let entries = ledger.entries(inSession: "sess-1", lookups: [])
        #expect(entries.map(\.brief) == ["mine"])
    }

    // MARK: - It is a ledger, not a live feed

    @Test("a dispatch is still listed after its live feed has been swept away")
    func dispatchOutlivesTheLiveFeed() {
        // The live feed drops a finished run after five minutes — it is the
        // "is it still going?" surface, and a scrollback is not its job.
        let monitor = DispatchActivityMonitor()
        let ledger = ActivityLedger()

        monitor.start(token: "tok", sessionID: "sess-1", transcriptPath: "/dev/null",
                      offset: 0, brief: "ship the thing")
        ledger.record(sessionID: "sess-1", token: "tok", brief: "ship the thing", at: epoch)
        monitor.stop(token: "tok", at: epoch)
        ledger.close(token: "tok", at: epoch.addingTimeInterval(30))

        let long = epoch.addingTimeInterval(DispatchActivityMonitor.finishedRetention + 60)
        monitor.poll(now: long)

        #expect(monitor.finishedRuns(inSession: "sess-1").isEmpty)
        let entries = ledger.entries(inSession: "sess-1", lookups: [])
        #expect(entries.count == 1)
        #expect(entries[0].isRunning == false)
    }

    @Test("a run still going reads as running; one that closed does not")
    func runningReflectsState() {
        let ledger = ActivityLedger()
        ledger.record(sessionID: "sess-1", token: "open", brief: "still going", at: epoch)
        ledger.record(sessionID: "sess-1", token: "shut", brief: "done", at: epoch)
        ledger.close(token: "shut", at: epoch.addingTimeInterval(5))

        let live = lookupRun(brief: "live look-up", startedAt: epoch)
        let done = lookupRun(brief: "done look-up", startedAt: epoch,
                             state: .answered(LookupAnswer(spoken: "s", detail: "d")),
                             finishedAt: epoch.addingTimeInterval(9))

        let entries = ledger.entries(inSession: "sess-1", lookups: [live, done])
        let byBrief = Dictionary(uniqueKeysWithValues: entries.map { ($0.brief, $0.isRunning) })
        #expect(byBrief["still going"] == true)
        #expect(byBrief["done"] == false)
        #expect(byBrief["live look-up"] == true)
        #expect(byBrief["done look-up"] == false)
    }

    @Test("the ledger is bounded — the oldest entries fall off, not the newest")
    func capDropsOldest() {
        let ledger = ActivityLedger()
        for index in 0...(ActivityLedger.maxDispatches) {
            ledger.record(sessionID: "sess-1", token: "tok-\(index)", brief: "brief-\(index)",
                          at: epoch.addingTimeInterval(Double(index)))
        }
        let entries = ledger.entries(inSession: "sess-1", lookups: [])
        #expect(entries.count == ActivityLedger.maxDispatches)
        #expect(entries.first?.brief == "brief-\(ActivityLedger.maxDispatches)")
        #expect(entries.last?.brief == "brief-1")
    }

    @Test("nothing dispatched yet is an empty list, not a phantom row")
    func emptyLedger() {
        let ledger = ActivityLedger()
        #expect(ledger.entries(inSession: "sess-1", lookups: []).isEmpty)
    }

    // MARK: - A run whose island was deleted is still listed

    @Test("deleting a look-up's working island does not remove it from the ledger")
    func deletedIslandStillListed() {
        let boardID = UUID()
        let coordinator = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let driver = WorkingIslandDriver(registry: registry)

        let run = lookupRun(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(run)
        let islandID = WorkingIslandDriver.islandID(for: run)
        #expect(coordinator.document[islandID] != nil)

        coordinator.removeIsland(islandID: islandID)
        #expect(coordinator.document[islandID] == nil)

        let ledger = ActivityLedger()
        let entries = ledger.entries(inSession: "sess-1", lookups: [run])
        #expect(entries.count == 1)
        // The entry still NAMES the island it owned — the view is what asks
        // the board whether it is still there, and offers the way back only
        // when it is.
        #expect(entries[0].islandID == islandID)
    }

    @Test("a dispatched brief has no island of its own to point at")
    func dispatchHasNoIsland() {
        let ledger = ActivityLedger()
        ledger.record(sessionID: "sess-1", token: "tok", brief: "ship it", at: epoch)
        #expect(ledger.entries(inSession: "sess-1", lookups: [])[0].islandID == nil)
    }
}

// MARK: - Getting from a row to its island

@Suite("BaseCanvasModel.reveal")
@MainActor
struct CanvasRevealTests {

    private static func island(id: String, frame: BoardRect) -> CanvasObject {
        CanvasObject(id: id, kind: .island, frame: frame, author: .model,
                     island: CanvasObject.IslandPayload(minimized: false))
    }

    @Test("reveal centres the camera on the island and selects it")
    func revealCentresAndSelects() {
        let model = BaseCanvasModel(
            islands: [Self.island(id: "far", frame: BoardRect(x: 4000, y: 3000, width: 400, height: 300))]
        )
        model.viewportSize = BoardSize(width: 800, height: 600)

        #expect(model.reveal("far"))
        // The island's centre (4200, 3150) sits at the middle of an 800x600
        // viewport at zoom 1 when the offset is (3800, 2850).
        #expect(model.viewport.offset == BoardPoint(x: 3800, y: 2850))
        #expect(model.selectedIslandID == "far")
        // Revealing is not focusing: the camera keeps the gestures.
        #expect(model.focusedIslandID == nil)
    }

    @Test("revealing an island that is not on the board changes nothing")
    func revealUnknownIsland() {
        let model = BaseCanvasModel(
            islands: [Self.island(id: "here", frame: BoardRect(x: 0, y: 0, width: 100, height: 100))]
        )
        model.viewportSize = BoardSize(width: 800, height: 600)
        let before = model.viewport

        #expect(model.reveal("gone") == false)
        #expect(model.viewport == before)
        #expect(model.selectedIslandID == nil)
    }
}
