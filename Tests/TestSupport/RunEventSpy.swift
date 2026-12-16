#if DEBUG
import Foundation
import Base
import Work

/// A run-event observer made of closures. The coordinator holds it weakly, so the test keeps it alive.
@MainActor
final class RunEventSpy: RunEventObserver {
    var onStarted: ((WorkRun) -> Void)?
    var onEvent: ((WorkRun, AgentStreamEvent) -> Void)?
    var onAnswered: ((WorkRun, LookupAnswer) -> Void)?
    var onFailed: ((WorkRun, String) -> Void)?
    var onCancelled: ((WorkRun) -> Void)?

    init(observing coordinator: LookupCoordinator) {
        coordinator.addObserver(self)
    }

    func runEvent(_ event: RunEvent) {
        switch event {
        case let .started(run): onStarted?(run)
        case let .agent(run, event): onEvent?(run, event)
        case let .answered(run, answer): onAnswered?(run, answer)
        case let .failed(run, reason): onFailed?(run, reason)
        case let .cancelled(run): onCancelled?(run)
        }
    }
}
#endif
