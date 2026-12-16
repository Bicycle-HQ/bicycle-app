import Foundation

// Plan staging starts the compile through this; `WorkflowCompiler` (Compose) implements it.

public struct WorkflowDraft: Sendable, Equatable {
    /// The words of the turn that asked for it.
    public var words: String
    /// The selected whiteboard part as `WorkflowDrawing` writes it; nil when the words alone are the source.
    public var drawing: String?
    /// Nil when the call failed or the reply was not a plan.
    public var plan: WorkflowPlan?
    /// `plan.validate()`, or why there is no plan.
    public var problems: [String]

    public init(words: String, drawing: String?, plan: WorkflowPlan?, problems: [String]) {
        self.words = words
        self.drawing = drawing
        self.plan = plan
        self.problems = problems
    }
}

/// One model call, from words or a drawing plus words.
public protocol WorkflowCompiling: Sendable {
    func compile(words: String, drawing: String?) async -> WorkflowDraft
}
