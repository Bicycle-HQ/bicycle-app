import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Stage
@testable import Work
@testable import TestSupport

// Wave 6 (VOI-232), Task 10, review focus 3: an agent event for a run whose
// working island the person removed, or whose board was closed, gets exactly
// the handling it got before the coordinator's callbacks became observers.
// The events travel the real path: a runner on its own thread, the
// coordinator's hop to the main actor, then whatever the app wires to the
// working island driver.

private final class StillClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private final class Pages {
    private(set) var documents: [String] = []
    func sent(_ id: String, _ message: IslandOutbound) {
        if case .setDocument = message { documents.append(id) }
    }
}

/// A runner that emits one event when the test says so, then answers.
private final class SteppedRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var emit: (@Sendable (AgentStreamEvent) -> Void)?
    private let done = DispatchSemaphore(value: 0)

    var closure: LookupCoordinator.Runner {
        { [self] _, _, _, _, _, onRaw in
            lock.lock(); emit = onRaw; lock.unlock()
            done.wait()
            return .success(LookupAnswer(spoken: "ok", detail: "ok"))
        }
    }

    var ready: Bool { lock.lock(); defer { lock.unlock() }; return emit != nil }
    func send(_ event: AgentStreamEvent) { lock.lock(); let e = emit; lock.unlock(); e?(event) }
    func finish() { done.signal() }
}

@MainActor
private func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

/// What `AppModel` wires between the coordinator and the driver for a run
/// start and a raw event, reduced to the two calls this suite is about.
@MainActor
private final class AppWiring: RunEventObserver {
    let driver: WorkingIslandDriver
    init(driver: WorkingIslandDriver) { self.driver = driver }
    func runEvent(_ event: RunEvent) {
        switch event {
        case let .started(run):
            guard WorkingIslandDriver.drivesIslands(run) else { return }
            driver.runStarted(run)
        case let .agent(run, event):
            guard WorkingIslandDriver.drivesIslands(run) else { return }
            driver.event(run, event)
        case .answered, .failed, .cancelled:
            break
        }
    }
}

@MainActor
@Suite("Working island: events after the island or board is gone")
struct WorkingIslandOrphanEventTests {

    private struct Rig {
        let boardID: UUID
        let canvas: BoardCanvasCoordinator
        let registry: CanvasCoordinatorRegistry
        let pages: Pages
        let lookups: LookupCoordinator
        let runner: SteppedRunner
        let wiring: AppWiring
        let traces: TraceBox
    }

    final class TraceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
        func add(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    }

    private func rig() -> Rig {
        let boardID = UUID()
        let pages = Pages()
        let canvas = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "sess-1", events: [],
            appendEvent: { _ in }, narrationSink: { _ in },
            sendToPage: { id, message in pages.sent(id, message) },
            clock: StillClock())
        let registry = CanvasCoordinatorRegistry()
        registry.register(canvas, for: boardID)
        let traces = TraceBox()
        let driver = WorkingIslandDriver(registry: registry, scheduler: { _, _ in }, trace: { traces.add($0) })
        let runner = SteppedRunner()
        let lookups = LookupCoordinator(ledger: nil, runner: runner.closure)
        let wiring = AppWiring(driver: driver)
        lookups.addObserver(wiring)
        return Rig(boardID: boardID, canvas: canvas, registry: registry, pages: pages,
                   lookups: lookups, runner: runner, wiring: wiring, traces: traces)
    }

    @Test("an event for a run whose island was removed does not bring the island back; the driver still renders its push")
    func islandRemoved() async {
        let r = rig()
        let run = r.lookups.start(brief: "find it", cwd: "/repo", parentSessionID: nil,
                                  scope: .board(id: r.boardID, sessionID: "sess-1"))
        let islandID = WorkingIslandDriver.islandID(for: run)
        #expect(r.canvas.document[islandID] != nil, "the run minted its island")
        #expect(await eventually { r.runner.ready })

        _ = r.canvas.removeIsland(islandID: islandID)
        #expect(r.canvas.document[islandID] == nil)
        let pushesBefore = r.traces.lines.filter { $0.hasPrefix("working island push") }.count

        r.runner.send(AgentStreamEvent(kind: .toolUse(id: "1", name: "Read", inputJSON: "{}")))
        #expect(await eventually { r.lookups.runs.first?.events.count == 1 })

        #expect(r.canvas.document[islandID] == nil, "a removed island stays removed")
        #expect(r.traces.lines.filter { $0.hasPrefix("working island push") }.count == pushesBefore + 1,
                "the driver still renders and traces its push, as it did before")
        r.runner.finish()
        #expect(await eventually { r.lookups.runs.first?.state.isTerminal == true })
        withExtendedLifetime(r.wiring) {}
    }

    @Test("an event for a run whose board was closed pushes nothing")
    func boardClosed() async {
        let r = rig()
        let run = r.lookups.start(brief: "find it", cwd: "/repo", parentSessionID: nil,
                                  scope: .board(id: r.boardID, sessionID: "sess-1"))
        let islandID = WorkingIslandDriver.islandID(for: run)
        #expect(await eventually { r.runner.ready })

        r.registry.unregister(r.boardID)
        let pagesBefore = r.pages.documents.count
        let pushesBefore = r.traces.lines.filter { $0.hasPrefix("working island push") }.count

        r.runner.send(AgentStreamEvent(kind: .toolUse(id: "1", name: "Read", inputJSON: "{}")))
        #expect(await eventually { r.lookups.runs.first?.events.count == 1 })

        #expect(r.pages.documents.count == pagesBefore, "nothing reaches a page")
        #expect(r.traces.lines.filter { $0.hasPrefix("working island push") }.count == pushesBefore,
                "no push is traced for a board that is gone")
        #expect(r.lookups.runs.first?.events.count == 1, "the coordinator still records the event")
        _ = islandID
        r.runner.finish()
        #expect(await eventually { r.lookups.runs.first?.state.isTerminal == true })
        withExtendedLifetime(r.wiring) {}
    }
}
