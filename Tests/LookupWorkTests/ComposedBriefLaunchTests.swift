import Foundation
import Testing
@testable import Base
@testable import Work
@testable import TestSupport

// The dispatch brief composer's other half: the run is minted with the
// person's words as its brief and title, and only the agent launch waits for
// the composed brief (owner's ruling, 2026-09-23).

/// Records every request the coordinator hands the runner.
private final class RecordingRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var _briefs: [String] = []
    var briefs: [String] { lock.lock(); defer { lock.unlock() }; return _briefs }

    var closure: LookupCoordinator.Runner {
        { [self] request, _, _, _, _, _ in
            lock.lock(); _briefs.append(request.brief); lock.unlock()
            return .success(.init(spoken: "done", detail: "done"))
        }
    }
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
@Suite("composed brief at launch")
struct ComposedBriefLaunchTests {

    @Test("the agent is sent the composed brief and the run keeps the person's words")
    func composedBriefReachesTheRunner() async {
        let runner = RecordingRunner()
        let coordinator = LookupCoordinator(ledger: nil, runner: runner.closure)
        let run = coordinator.start(brief: "look into that", cwd: "/r", parentSessionID: nil,
                                    scope: .session(id: "s"),
                                    agentBrief: "Task: find why the upload test fails.")
        #expect(run.brief == "look into that")
        #expect(await eventually { coordinator.runs.first?.state.isTerminal == true })
        #expect(runner.briefs == ["Task: find why the upload test fails."])
        #expect(coordinator.runs.first?.brief == "look into that")
        #expect(coordinator.runs.first?.deliveredBrief == "Task: find why the upload test fails.")
    }

    @Test("a run with no agent brief sends the person's words")
    func nilComposedBriefSendsTheBrief() async {
        let runner = RecordingRunner()
        let coordinator = LookupCoordinator(ledger: nil, runner: runner.closure)
        _ = coordinator.start(brief: "look into that", cwd: "/r", parentSessionID: nil,
                              scope: .session(id: "s"))
        #expect(await eventually { coordinator.runs.first?.state.isTerminal == true })
        #expect(runner.briefs == ["look into that"])
        #expect(coordinator.runs.first?.deliveredBrief == nil)
    }
}
