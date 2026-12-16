import Base
import Runtime
import KnowledgeBase
import Foundation

public struct PiHarness: HarnessAdapter {
    public var binaryOverride: String?
    public init(binaryOverride: String? = nil) { self.binaryOverride = binaryOverride }
    public var id: HarnessID { .pi }
    public var displayName: String { HarnessRoster.builtIn.displayName(for: id) }
    public var departureSentence: String? { HarnessRoster.builtIn.departureSentence(for: id) }
    public var capabilities: HarnessCapabilities {
        HarnessCapabilities(resume: .pinnedAtStart, forksParentSession: false,
                            interactiveApprovals: false, modelSelection: true,
                            governance: .none, runOutlivesCanvas: false)
    }
    /// A question's run changes no files.
    public var readOnlyGovernance: String? { ExternalHarnessRunner.readOnlyGovernance }
    public var dispatchModels: [(id: String, name: String)] { [] }
    public var defaultRunSettings: HarnessRunSettings { HarnessRunSettings(model: "default") }
    public func executablePath() -> String? {
        if let binaryOverride {
            return FileManager.default.isExecutableFile(atPath: binaryOverride) ? binaryOverride : nil
        }
        return ExternalHarnessRunner.executable("pi")
    }
    public func reasoningEfforts(model: String?) -> [ReasoningEffort] {
        [.modelDefault, .none, .minimal, .low, .medium, .high, .xhigh, .max]
    }
    public func compatibleEffort(_ effort: ReasoningEffort, model: String) -> ReasoningEffort { effort }
    public func settings(from choice: DispatchChoice) -> HarnessRunSettings {
        HarnessRunSettings(model: choice.model,
                           effort: choice.effort == .none ? "off" : choice.effort.flagValue)
    }
    public func defaultModel(in settings: VoiceTuningSettings) -> String { settings.piLookupModel }
    // Browser tools (`request.browserTools`) are not passed to this harness.
    public func run(_ request: LookupRequest, settings: HarnessRunSettings,
                    cancellation: ProcessRunner.CancelToken?,
                    permissionHandler: AgentConversation.PermissionHandler?,
                    onActivity: (@Sendable (String) -> Void)?,
                    onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure> {
        ExternalHarnessRunner.run(.pi, request: request, settings: settings,
                                  binaryOverride: binaryOverride,
                                  cancellation: cancellation, onActivity: onActivity,
                                  onRawEvent: onRawEvent)
    }
}
