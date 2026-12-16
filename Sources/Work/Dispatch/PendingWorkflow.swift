import Base
import Foundation

/// Nothing runs before the person confirms the plan sheet.
package struct PendingWorkflow: Identifiable, Equatable {
    package let id: UUID
    package var plan: WorkflowPlan
    /// `plan.validate()`; Run is off while non-empty.
    package var problems: [String]
    /// Refusals beyond the plan's own problems; shown, but Run stays on.
    package var refusals: [String] = []
    package let source: WorkflowDraft
    package let session: AgentSession
    package let boardID: UUID
    package var lane: TurnLane
    /// Added to entry steps only at Run (`WorkflowPlan.withInput`), so saving the plan never saves it.
    package var input: String?

    package init(id: UUID = UUID(), plan: WorkflowPlan, problems: [String], source: WorkflowDraft,
                 session: AgentSession, boardID: UUID, lane: TurnLane, input: String? = nil) {
        self.id = id
        self.plan = plan
        self.problems = problems
        self.source = source
        self.session = session
        self.boardID = boardID
        self.lane = lane
        self.input = input
    }

    package var canRun: Bool { problems.isEmpty }
}
