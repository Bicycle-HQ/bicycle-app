import Base
import Runtime
import KnowledgeBase
import Foundation

public struct CursorHarness: HarnessAdapter {
    public var base: CursorRunner.Options

    public init(base: CursorRunner.Options = CursorRunner.Options()) {
        self.base = base
    }

    public var id: HarnessID { .cursor }
    public var displayName: String { HarnessRoster.builtIn.displayName(for: id) }
    public var departureSentence: String? { HarnessRoster.builtIn.departureSentence(for: id) }

    public var capabilities: HarnessCapabilities {
        HarnessCapabilities(resume: .learnedAfterRun, forksParentSession: false, interactiveApprovals: false,
                            modelSelection: true, governance: .sandbox, runOutlivesCanvas: false)
    }

    public var dispatchModels: [(id: String, name: String)] { [] }

    public var defaultRunSettings: HarnessRunSettings {
        HarnessRunSettings(model: VoiceTuningSettings.defaultCursorLookupModel, governance: nil)
    }

    public func executablePath() -> String? { base.resolvedBinary() }

    public func reasoningEfforts(model: String?) -> [ReasoningEffort] { [.modelDefault] }

    public func compatibleEffort(_ effort: ReasoningEffort, model: String) -> ReasoningEffort { .modelDefault }

    public func settings(from choice: DispatchChoice) -> HarnessRunSettings {
        HarnessRunSettings(model: choice.model, effort: nil, governance: choice.codexSandbox.rawValue)
    }

    public func defaultModel(in settings: VoiceTuningSettings) -> String { settings.cursorLookupModel }

    /// Read-only sends no `--force`.
    public var readOnlyGovernance: String? { CodexSandboxMode.readOnly.rawValue }

    // Browser tools (`request.browserTools`) are not passed to this harness.
    public func run(_ request: LookupRequest, settings: HarnessRunSettings,
                    cancellation: ProcessRunner.CancelToken?,
                    permissionHandler: AgentConversation.PermissionHandler?,
                    onActivity: (@Sendable (String) -> Void)?,
                    onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure> {
        var options = base
        options.model = settings.model
        options.governance = settings.governance
        return CursorRunner.run(request, options: options, cancellation: cancellation,
                                onActivity: onActivity, onRawEvent: onRawEvent)
    }
}
