import Base
import Foundation
import Runtime

/// Always an agent CLI; there is no API route and no fallback to another agent.
public struct KnowledgeBasePlan: Sendable, Equatable {
    public var harness: HarnessID
    /// `nil` or "default" passes no model flag.
    public var model: String?
    /// `nil` passes no effort flag.
    public var effort: String?

    public init(harness: HarnessID, model: String?, effort: String?) {
        self.harness = harness
        self.model = model
        self.effort = effort
    }

    public static let harnesses: [HarnessID] = [.claude, .codex, .cursor, .opencode, .pi]

    public var agentName: String { KnowledgeBaseRunner.displayName(harness) }

    /// The custom endpoint route changes nothing here: the run needs an agent CLI to read the folder.
    public static func resolve(settings: VoiceTuningSettings, board: Board?) -> KnowledgeBasePlan? {
        guard let board else { return nil }
        let boardHarness: HarnessID = switch board.target {
        case let .headless(agent, _): agent
        }
        let choice = WorkingMemoryModelChoice(stored: settings.workingMemoryModel)
        let harness: HarnessID
        let model: String?
        switch choice {
        case .boardAgent:
            harness = boardHarness
            model = defaultModel(for: boardHarness, settings: settings)
        case .claudeOpus:
            (harness, model) = (.claude, WorkingMemoryModelChoice.claudeOpusModel)
        case .claudeSonnet55, .claudeSonnet, .claudeHaiku:
            (harness, model) = (.claude, choice.stored)
        case .gptSol:
            (harness, model) = (.codex, WorkingMemoryModelChoice.gptSolModel)
        case .gptTerra:
            (harness, model) = (.codex, ModelCatalog.ID.gpt56Terra)
        case let .custom(id):
            (harness, model) = (boardHarness, id)
        }
        return KnowledgeBasePlan(harness: harness, model: model,
                                 effort: effort(setting: settings.knowledgeBaseEffort, harness: harness, model: model))
    }

    public static func defaultModel(for harness: HarnessID, settings: VoiceTuningSettings) -> String? {
        switch harness {
        case .claude: ModelCatalog.Role.memoryManagerClaude
        case .codex: ModelCatalog.Role.memoryManagerCodex
        case .cursor: settings.cursorLookupModel
        case .opencode: settings.opencodeLookupModel
        case .pi: settings.piLookupModel
        default: nil
        }
    }

    /// Empty, unknown or unsupported passes no flag; Cursor has none.
    public static func effort(setting: String, harness: HarnessID, model: String?) -> String? {
        let trimmed = setting.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let wanted = ReasoningEffort(rawValue: trimmed),
              let adapter = HarnessRegistry.current.adapter(for: harness) else { return nil }
        let effort = adapter.compatibleEffort(wanted, model: model ?? "")
        if harness == .pi, effort == .none { return "off" }
        return effort.flagValue
    }

    /// Nil for an API-route producer or a harness with no recipe; the board's plan is used then.
    public static func stored(_ producer: RepoRecord.Producer) -> KnowledgeBasePlan? {
        guard (producer.route ?? "cli") == "cli", !producer.harness.isEmpty else { return nil }
        let harness = HarnessID(rawValue: producer.harness)
        guard harnesses.contains(harness) else { return nil }
        return KnowledgeBasePlan(harness: harness, model: producer.model, effort: producer.effort)
    }

    public var producer: RepoRecord.Producer {
        RepoRecord.Producer(harness: harness.rawValue, model: model, effort: effort, route: "cli")
    }
}
