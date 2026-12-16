import Foundation
import Testing
@testable import Base
@testable import Work

// Wave 6 (VOI-232), Task 10: the coordinator's five lifecycle callbacks
// became one observer list. Observers are called synchronously, in
// registration order, at exactly the points the callbacks fired, and are
// held weakly.

@MainActor
private final class Log {
    private(set) var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
}

@MainActor
private final class Observer: RunEventObserver {
    let name: String
    let log: Log
    init(_ name: String, _ log: Log) { self.name = name; self.log = log }
    func runEvent(_ event: RunEvent) {
        switch event {
        case .started: log.add("\(name) started")
        case let .agent(_, event):
            if case let .text(text) = event.kind { log.add("\(name) agent \(text)") } else { log.add("\(name) agent") }
        case let .answered(_, answer): log.add("\(name) answered \(answer.spoken)")
        case let .failed(_, reason): log.add("\(name) failed \(reason)")
        case .cancelled: log.add("\(name) cancelled")
        }
    }
}

/// A runner held open until the test lets it go.
private final class HeldRunner: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _entered = false
    var entered: Bool { lock.lock(); defer { lock.unlock() }; return _entered }
    let events: [String]
    let result: Result<LookupAnswer, LookupFailure>

    init(events: [String] = [], result: Result<LookupAnswer, LookupFailure> = .success(LookupAnswer(spoken: "done", detail: "d"))) {
        self.events = events
        self.result = result
    }

    var closure: LookupCoordinator.Runner {
        { [self] _, _, token, _, _, onRaw in
            for text in events { onRaw(AgentStreamEvent(kind: .text(text: text))) }
            lock.lock(); _entered = true; lock.unlock()
            while gate.wait(timeout: .now() + 0.02) == .timedOut {
                if token.isCancelled { return .failure(.cancelled) }
            }
            return result
        }
    }

    func release() { gate.signal() }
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

@MainActor
@Suite("RunEvent observers")
struct RunEventObserverTests {
    private let scope = ConversationScope.session(id: "main")

    @Test("started, three agent events and the answer reach two observers in that order, A before B each time")
    func orderAcrossObservers() async {
        let log = Log()
        let runner = HeldRunner(events: ["one", "two", "three"])
        let coordinator = LookupCoordinator(ledger: nil, runner: runner.closure)
        let a = Observer("A", log), b = Observer("B", log)
        coordinator.addObserver(a)
        coordinator.addObserver(b)

        _ = coordinator.start(brief: "q", cwd: "/r", parentSessionID: nil, scope: scope)
        #expect(log.lines == ["A started", "B started"], "both observers ran before start returned")

        #expect(await eventually { log.lines.count == 8 })
        runner.release()
        #expect(await eventually { log.lines.count == 10 })
        #expect(log.lines == [
            "A started", "B started",
            "A agent one", "B agent one",
            "A agent two", "B agent two",
            "A agent three", "B agent three",
            "A answered done", "B answered done",
        ])
        withExtendedLifetime((a, b)) {}
    }

    @Test("an observer sees the run as the coordinator already records it")
    func observersSeeRecordedState() async {
        let runner = HeldRunner(events: ["x"])
        let coordinator = LookupCoordinator(ledger: nil, runner: runner.closure)
        let checker = StateChecker(coordinator)
        coordinator.addObserver(checker)
        let run = coordinator.start(brief: "q", cwd: "/r", parentSessionID: nil, scope: scope)
        #expect(await eventually { runner.entered && checker.agentEventsSeen == 1 })
        runner.release()
        #expect(await eventually { checker.answeredStateSeen != nil })
        #expect(checker.eventsRecordedAtAgent == [1], "the event is appended to the run before observers hear of it")
        if case .answered = checker.answeredStateSeen {} else { Issue.record("the run is answered before observers hear of it") }
        _ = run
        withExtendedLifetime(checker) {}
    }

    @Test("a cancel reaches every observer before cancel returns")
    func cancelIsSynchronous() async {
        let log = Log()
        let runner = HeldRunner()
        let coordinator = LookupCoordinator(ledger: nil, runner: runner.closure)
        let a = Observer("A", log), b = Observer("B", log)
        coordinator.addObserver(a)
        coordinator.addObserver(b)
        let run = coordinator.start(brief: "q", cwd: "/r", parentSessionID: nil, scope: scope)
        coordinator.cancel(run.id)
        #expect(log.lines == ["A started", "B started", "A cancelled", "B cancelled"])
        withExtendedLifetime((a, b)) {}
    }

    @Test("a failure carries the spoken reason, as the callback did")
    func failureReason() async {
        let log = Log()
        let runner = HeldRunner(result: .failure(.idle(seconds: 120, partial: nil)))
        let coordinator = LookupCoordinator(ledger: nil, runner: runner.closure)
        let a = Observer("A", log)
        coordinator.addObserver(a)
        _ = coordinator.start(brief: "q", cwd: "/r", parentSessionID: nil, scope: scope)
        runner.release()
        #expect(await eventually { log.lines.count == 2 })
        #expect(log.lines.last == "A failed \(LookupFailure.idle(seconds: 120, partial: nil).spokenReason)")
        withExtendedLifetime(a) {}
    }

    @Test("an observer that has gone away is skipped; the others still hear every event")
    func deallocatedObserverIsSkipped() async {
        let log = Log()
        let runner = HeldRunner()
        let coordinator = LookupCoordinator(ledger: nil, runner: runner.closure)
        var gone: Observer? = Observer("gone", log)
        let kept = Observer("kept", log)
        coordinator.addObserver(gone!)
        coordinator.addObserver(kept)
        weak var probe = gone
        gone = nil
        #expect(probe == nil, "the coordinator holds observers weakly")

        _ = coordinator.start(brief: "q", cwd: "/r", parentSessionID: nil, scope: scope)
        runner.release()
        #expect(await eventually { log.lines.count == 2 })
        #expect(log.lines == ["kept started", "kept answered done"])
        withExtendedLifetime(kept) {}
    }
}

@MainActor
private final class StateChecker: RunEventObserver {
    let coordinator: LookupCoordinator
    private(set) var agentEventsSeen = 0
    private(set) var eventsRecordedAtAgent: [Int] = []
    private(set) var answeredStateSeen: WorkRun.State?
    init(_ coordinator: LookupCoordinator) { self.coordinator = coordinator }
    func runEvent(_ event: RunEvent) {
        switch event {
        case let .agent(run, _):
            agentEventsSeen += 1
            eventsRecordedAtAgent.append(coordinator.runs.first { $0.id == run.id }?.events.count ?? -1)
        case let .answered(run, _):
            answeredStateSeen = coordinator.runs.first { $0.id == run.id }?.state
        default:
            break
        }
    }
}
