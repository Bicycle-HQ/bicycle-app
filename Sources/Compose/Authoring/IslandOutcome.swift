import Foundation

// In Compose, not Base, because both values carry the author's own types.

/// An authored job that landed: what `onComplete` received.
public struct IslandLanding: Sendable {
    public let job: AuthoringCoordinator.Job
    public let outcome: AuthoringRunner.Outcome

    public init(job: AuthoringCoordinator.Job, outcome: AuthoringRunner.Outcome) {
        self.job = job
        self.outcome = outcome
    }
}

/// The reason is already a sentence for the ear.
public struct IslandFailure: Sendable {
    public let job: AuthoringCoordinator.Job
    public let reason: String

    public init(job: AuthoringCoordinator.Job, reason: String) {
        self.job = job
        self.reason = reason
    }
}

public enum IslandOutcome: Sendable {
    case landed(IslandLanding)
    case failed(IslandFailure)
    /// The board agent's answer to the writer's `NEEDS:` question landed on the island.
    case needsAnswered(IslandLanding)
}

@MainActor
public protocol IslandOutcomeObserver: AnyObject {
    func islandOutcome(_ outcome: IslandOutcome)
}

@MainActor
public protocol IslandOutcomes: AnyObject {
    /// Called synchronously in registration order, held weakly.
    func addObserver(_ observer: any IslandOutcomeObserver)
}

@MainActor
struct WeakIslandOutcomeObserver {
    weak var observer: (any IslandOutcomeObserver)?
    init(_ observer: any IslandOutcomeObserver) { self.observer = observer }
}
