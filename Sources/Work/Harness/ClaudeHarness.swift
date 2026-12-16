import Base
import Runtime
import KnowledgeBase
import Foundation

/// Each run starts fresh, forks a board session or resumes its task's session; `Board.choose` decides.
public struct ClaudeHarness: HarnessAdapter {
    /// `model`, `effort` and `permissionMode` are overwritten from `HarnessRunSettings` on every run.
    public var base: LookupRunner.Options

    public init(base: LookupRunner.Options = LookupRunner.Options()) {
        self.base = base
    }

    public var id: HarnessID { .claude }
    public var displayName: String { HarnessRoster.builtIn.displayName(for: id) }
    /// None for Claude: the board's own agent is not named before a confirmation.
    public var departureSentence: String? { HarnessRoster.builtIn.departureSentence(for: id) }

    public var capabilities: HarnessCapabilities {
        HarnessCapabilities(resume: .pinnedAtStart, forksParentSession: true, interactiveApprovals: true,
                            modelSelection: true, governance: .permissionMode, runOutlivesCanvas: true,
                            acceptsMessagesMidRun: true)
    }

    public var dispatchModels: [(id: String, name: String)] { ModelCatalog.claudeDispatch }

    public var defaultRunSettings: HarnessRunSettings {
        let defaults = LookupRunner.Options()
        return HarnessRunSettings(model: defaults.model, effort: defaults.effort,
                                  governance: defaults.permissionMode)
    }

    public func executablePath() -> String? {
        if let override = base.commandOverride { return override.binary }
        return base.candidateBinaries.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func reasoningEfforts(model: String?) -> [ReasoningEffort] {
        [.modelDefault, .low, .medium, .high, .xhigh, .max]
    }

    public func compatibleEffort(_ effort: ReasoningEffort, model: String) -> ReasoningEffort {
        reasoningEfforts(model: model).contains(effort) ? effort : .modelDefault
    }

    public func settings(from choice: DispatchChoice) -> HarnessRunSettings {
        HarnessRunSettings(model: choice.model,
                           effort: compatibleEffort(choice.effort, model: choice.model).flagValue,
                           governance: choice.permissionMode.flagValue)
    }

    public func defaultModel(in settings: VoiceTuningSettings) -> String { settings.lookupModel }

    /// Plan mode: the run reads and proposes, and changes nothing.
    public var readOnlyGovernance: String? { BackgroundPermissionMode.plan.flagValue }

    public static let presentationSkillIdleTimeout: TimeInterval = 300

    public func run(_ request: LookupRequest, settings: HarnessRunSettings,
                    cancellation: ProcessRunner.CancelToken?,
                    permissionHandler: AgentConversation.PermissionHandler?,
                    onActivity: (@Sendable (String) -> Void)?,
                    onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure> {
        var options = base
        options.model = settings.model
        options.effort = settings.effort
        options.permissionMode = settings.governance
        // No hook when the script cannot be written; the prompt and the answer schema still ask for a
        // recipe.
        options.noServeHookPath = try? NoServeHook.installIfNeeded().path
        options.appDataGuardPath = AppDataGuard.hookPathForRun()
        // Folders Bicycle added to the run stay open.
        options.privacyGuardCommand = PrivacyGuard.command(label: PrivacyGuard.label(for: request),
                                                           board: request.boardID,
                                                           allow: request.addedDirectories)
        options.mcpConfigJSON = request.browserTools.flatMap(Self.mcpConfigJSON)
        // A presentation run writes its last plan field and the whole plan in one go, so it gets more
        // quiet time than a look-up's two minutes.
        if request.presentationSkill != nil {
            options.idleTimeout = max(options.idleTimeout, Self.presentationSkillIdleTimeout)
        }
        return LookupRunner.run(request, options: options, cancellation: cancellation,
                                permissionHandler: permissionHandler,
                                onActivity: onActivity, onRawEvent: onRawEvent)
    }

    // MARK: - Browser tools

    nonisolated static func mcpConfigJSON(_ endpoint: BrowserToolsEndpoint) -> String? {
        let config: [String: Any] = ["mcpServers": [BrowserToolsEndpoint.serverName: [
            "type": "http", "url": endpoint.url,
            "headers": ["Authorization": "Bearer \(endpoint.token)"],
        ]]]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Transcripts

    /// Claude files a cwd's transcripts under this name: every character but ASCII letters and digits becomes a dash.
    nonisolated static func projectSlug(_ cwd: String) -> String {
        String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }
}
