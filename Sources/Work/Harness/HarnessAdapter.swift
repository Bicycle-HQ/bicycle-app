import Base
import Runtime
import KnowledgeBase
import Foundation

public enum Governance: Sendable, Equatable {
    case none
    case permissionMode
    case sandbox
}

/// Capabilities as data, so callers ask the adapter instead of comparing ids.
public struct HarnessCapabilities: Sendable, Equatable {
    public var resume: ResumeModel
    public var forksParentSession: Bool
    /// A harness without it is governed by its flags alone.
    public var interactiveApprovals: Bool
    public var modelSelection: Bool
    public var governance: Governance
    /// A run that is Canvas's own child cannot, so a dispatch open at launch is withdrawn as lost.
    public var runOutlivesCanvas: Bool
    /// Without it, a task's refinement becomes a resumed run once the current one ends.
    public var acceptsMessagesMidRun: Bool
    /// Codex's `exec fork`; a harness with `forksParentSession` does this too.
    public var forksOwnContinuation: Bool

    public init(resume: ResumeModel, forksParentSession: Bool, interactiveApprovals: Bool,
                modelSelection: Bool, governance: Governance, runOutlivesCanvas: Bool,
                acceptsMessagesMidRun: Bool = false, forksOwnContinuation: Bool = false) {
        self.acceptsMessagesMidRun = acceptsMessagesMidRun
        self.forksOwnContinuation = forksOwnContinuation || forksParentSession
        self.resume = resume
        self.forksParentSession = forksParentSession
        self.interactiveApprovals = interactiveApprovals
        self.modelSelection = modelSelection
        self.governance = governance
        self.runOutlivesCanvas = runOutlivesCanvas
    }
}

/// `nil` sends no flag, leaving the harness's own configuration in charge.
public struct HarnessRunSettings: Sendable, Equatable {
    public var model: String?
    public var effort: String?
    public var governance: String?

    public init(model: String? = nil, effort: String? = nil, governance: String? = nil) {
        self.model = model
        self.effort = effort
        self.governance = governance
    }
}

extension HarnessAdapter {
    public var readOnlyGovernance: String? { nil }
}

/// Everything that differs between agents lives behind this protocol; callers never compare a `HarnessID`.
public protocol HarnessAdapter: Sendable {
    var id: HarnessID { get }
    var displayName: String { get }
    var departureSentence: String? { get }
    var capabilities: HarnessCapabilities { get }
    var dispatchModels: [(id: String, name: String)] { get }
    var defaultRunSettings: HarnessRunSettings { get }
    func executablePath() -> String?
    func reasoningEfforts(model: String?) -> [ReasoningEffort]
    func compatibleEffort(_ effort: ReasoningEffort, model: String) -> ReasoningEffort
    func settings(from choice: DispatchChoice) -> HarnessRunSettings
    func defaultModel(in settings: VoiceTuningSettings) -> String
    /// An explanation or review is dispatched with it; `nil` when the harness has none.
    var readOnlyGovernance: String? { get }
    /// Blocking. Runs on the coordinator's queue, never the main actor.
    func run(_ request: LookupRequest, settings: HarnessRunSettings,
             cancellation: ProcessRunner.CancelToken?,
             permissionHandler: AgentConversation.PermissionHandler?,
             onActivity: (@Sendable (String) -> Void)?,
             onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure>
}
