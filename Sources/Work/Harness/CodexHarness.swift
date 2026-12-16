import Base
import Runtime
import KnowledgeBase
import Foundation

/// Codex mints its thread id on the first `--json` line, so a board's continuation is learned after a
/// run, not pinned before it.
public struct CodexHarness: HarnessAdapter {
    /// `model`, `effort` and `sandbox` are overwritten from `HarnessRunSettings` on every run.
    public var base: CodexRunner.Options

    public init(base: CodexRunner.Options = CodexRunner.Options()) {
        self.base = base
    }

    public var id: HarnessID { .codex }
    public var displayName: String { HarnessRoster.builtIn.displayName(for: id) }
    /// Handing the brief to another vendor's agent is a different thing to say yes to, so Codex is
    /// always named.
    public var departureSentence: String? { HarnessRoster.builtIn.departureSentence(for: id) }

    public var capabilities: HarnessCapabilities {
        HarnessCapabilities(resume: .learnedAfterRun, forksParentSession: false, interactiveApprovals: false,
                            modelSelection: true, governance: .sandbox, runOutlivesCanvas: false,
                            forksOwnContinuation: true)
    }

    public var dispatchModels: [(id: String, name: String)] { ModelCatalog.codexDispatch }

    public var defaultRunSettings: HarnessRunSettings {
        let defaults = CodexRunner.Options()
        return HarnessRunSettings(model: defaults.model, effort: defaults.effort, governance: defaults.sandbox)
    }

    public func executablePath() -> String? { base.resolvedBinary() }

    public func reasoningEfforts(model: String?) -> [ReasoningEffort] { Self.reasoningEfforts(model: model) }

    public func compatibleEffort(_ effort: ReasoningEffort, model: String) -> ReasoningEffort {
        Self.compatibleEffort(effort, model: model)
    }

    /// Never `allCases`: Codex validates effort against the model before it starts.
    /// From Codex 0.156.1's `models_cache.json`; an unknown model gets the shared scale.
    static func reasoningEfforts(model: String?) -> [ReasoningEffort] {
        let selectedModel = model ?? ModelCatalog.Role.dispatchCodex
        var levels: [ReasoningEffort] = [.modelDefault]
        if usesGPT56Scale(selectedModel) { levels.append(.none) }
        levels += [.low, .medium, .high, .xhigh]
        if takesMax.contains(selectedModel) { levels.append(.max) }
        if takesUltra.contains(selectedModel) { levels.append(.ultra) }
        return levels
    }

    private static let takesMax: Set<String> = [
        ModelCatalog.ID.gpt56Astra, ModelCatalog.ID.gpt6Sol, ModelCatalog.ID.gpt6Luna,
        ModelCatalog.ID.gpt56Sol, ModelCatalog.ID.gpt56Terra, ModelCatalog.ID.gpt56Luna,
    ]

    private static let takesUltra: Set<String> = [
        ModelCatalog.ID.gpt56Astra, ModelCatalog.ID.gpt6Sol,
        ModelCatalog.ID.gpt56Sol, ModelCatalog.ID.gpt56Terra,
    ]

    /// `minimal` and GPT-5.6's `none` mean the same thing. Static so `CodexRunner.arguments` needs no
    /// registry.
    static func compatibleEffort(_ effort: ReasoningEffort, model: String) -> ReasoningEffort {
        if reasoningEfforts(model: model).contains(effort) { return effort }
        if effort == .minimal, usesGPT56Scale(model) { return .none }
        return .modelDefault
    }

    public func settings(from choice: DispatchChoice) -> HarnessRunSettings {
        HarnessRunSettings(model: choice.model,
                           effort: compatibleEffort(choice.effort, model: choice.model).flagValue,
                           governance: choice.codexSandbox.flagValue)
    }

    public func defaultModel(in settings: VoiceTuningSettings) -> String { settings.codexLookupModel }

    /// `-s read-only` on a fresh run, `sandbox_mode` config on a resumed or forked one.
    public var readOnlyGovernance: String? { CodexSandboxMode.readOnly.flagValue }

    /// `codex exec` has no stdio permission channel, so `permissionHandler` is dropped and the sandbox
    /// flag governs.
    public func run(_ request: LookupRequest, settings: HarnessRunSettings,
                    cancellation: ProcessRunner.CancelToken?,
                    permissionHandler: AgentConversation.PermissionHandler?,
                    onActivity: (@Sendable (String) -> Void)?,
                    onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure> {
        var options = base
        options.model = settings.model
        options.effort = settings.effort
        options.sandbox = settings.governance
        return CodexRunner.run(request, options: options, cancellation: cancellation,
                               onActivity: onActivity, onRawEvent: onRawEvent)
    }

    static func usesGPT56Scale(_ model: String) -> Bool {
        switch model {
        case ModelCatalog.ID.gpt56Luna, ModelCatalog.ID.gpt56Terra, ModelCatalog.ID.gpt56Sol:
            return true
        default:
            return false
        }
    }
}
