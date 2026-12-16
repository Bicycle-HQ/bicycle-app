import Foundation
/// Runs the parts of a TurnPlan that move the view or a walk; returns the actions that ran, so the voice claims only those.
public protocol PlanStaging: Sendable {
    func stage(_ plan: Decide.TurnPlan) async -> [Decide.Action]
    /// A held pause plan is never staged, so the turn, not the version, says when a turn begins.
    func stage(_ plan: Decide.TurnPlan, turn: UUID) async -> [Decide.Action]
    /// A walk a pause plan started that the final plan dropped (`Decide.Revision.walkWithdrawn`).
    func withdraw(walk: Walk) async
    /// Called once per plan version that runs; a later version of the same turn adds only its islands.
    func applyTaskRoute(_ route: Decide.BoardTaskRoute, instruction: String, islandIDs: [String],
                        turn: UUID) async
    func showTaskArea(_ taskID: UUID) async
    /// A voice-only answer: a walk a question paused goes on, as after a staged reply.
    func replied(_ plan: Decide.TurnPlan, turn: UUID) async
    /// Once per turn (`turn` nil: no dedupe). `.dispatched` is applied by the reply that sends it.
    func applyAgentRun(_ plan: Decide.TurnPlan, turn: UUID?) async
    /// Once per turn (`turn` nil: no dedupe).
    func applyBrainstorm(_ plan: Decide.TurnPlan, turn: UUID?) async
    /// Once per turn (`turn` nil: no dedupe).
    func applyDecision(_ plan: Decide.TurnPlan, turn: UUID?) async
}

extension PlanStaging {
    public func stage(_ plan: Decide.TurnPlan, turn: UUID) async -> [Decide.Action] {
        await stage(plan)
    }

    public func withdraw(walk: Walk) async {}

    public func applyTaskRoute(_ route: Decide.BoardTaskRoute, instruction: String, islandIDs: [String],
                               turn: UUID) async {}

    public func showTaskArea(_ taskID: UUID) async {}

    public func replied(_ plan: Decide.TurnPlan, turn: UUID) async {}

    public func applyAgentRun(_ plan: Decide.TurnPlan, turn: UUID?) async {}

    public func applyBrainstorm(_ plan: Decide.TurnPlan, turn: UUID?) async {}

    public func applyDecision(_ plan: Decide.TurnPlan, turn: UUID?) async {}
}

/// The default until the app supplies its own.
public struct NoPlanStaging: PlanStaging {
    public init() {}
    public func stage(_ plan: Decide.TurnPlan) async -> [Decide.Action] { [] }
}

/// The default until the app supplies its own.
public struct EmptyBoardStateProvider: BoardStateProvider {
    public init() {}
    public func boardState() async -> Decide.BoardState { Decide.BoardState() }
}
