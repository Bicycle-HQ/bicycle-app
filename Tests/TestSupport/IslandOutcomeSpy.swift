#if DEBUG
import Foundation
import Compose

/// An island-outcome observer made of closures. The coordinator holds it weakly, so the test keeps it alive.
@MainActor
final class IslandOutcomeSpy: IslandOutcomeObserver {
    var onComplete: ((AuthoringCoordinator.Job, AuthoringRunner.Outcome) -> Void)?
    var onFailed: ((AuthoringCoordinator.Job, String) -> Void)?

    init(observing coordinator: AuthoringCoordinator) {
        coordinator.addObserver(self)
    }

    func islandOutcome(_ outcome: IslandOutcome) {
        switch outcome {
        case let .landed(landing): onComplete?(landing.job, landing.outcome)
        case let .failed(failure): onFailed?(failure.job, failure.reason)
        case .needsAnswered: break
        }
    }
}
#endif
