import Base
import Runtime
import KnowledgeBase
import Foundation

/// Stored as `String?` so old settings decode; `nil` or "" is `.boardAgent`, an unknown id is `.custom`.
public enum WorkingMemoryModelChoice: Sendable, Equatable, Hashable {
    /// Claude Opus for a Claude board, GPT-Sol for a Codex board, by API, not the agent's login.
    case boardAgent
    case claudeOpus
    case gptSol
    case claudeSonnet55
    case claudeSonnet
    case claudeHaiku
    case gptTerra
    case custom(String)

    public static let claudeOpusModel = ModelCatalog.Role.memoryManagerClaude
    public static let gptSolModel = ModelCatalog.Role.memoryManagerCodex

    /// Old stored value, read as `.gptSol`; never written.
    static let legacyGPTSolModel = "gpt-sol"

    /// Old stored values, read as the same choice; never written.
    static let legacyClaudeOpusModels: Set<String> = [ModelCatalog.ID.claudeOpus5]
    static let legacyGPTSolModels: Set<String> = [legacyGPTSolModel, ModelCatalog.ID.gpt56Sol]

    public static let pickerChoices: [WorkingMemoryModelChoice] = [
        .boardAgent, .claudeOpus, .gptSol, .claudeSonnet55, .claudeSonnet, .claudeHaiku, .gptTerra,
    ]

    public init(stored: String?) {
        let trimmed = stored?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch trimmed {
        case "": self = .boardAgent
        case Self.claudeOpusModel: self = .claudeOpus
        case Self.gptSolModel: self = .gptSol
        case _ where Self.legacyClaudeOpusModels.contains(trimmed): self = .claudeOpus
        case _ where Self.legacyGPTSolModels.contains(trimmed): self = .gptSol
        case ModelCatalog.ID.claudeSonnet55: self = .claudeSonnet55
        case ModelCatalog.ID.claudeSonnet5: self = .claudeSonnet
        case ModelCatalog.ID.claudeHaiku45: self = .claudeHaiku
        case ModelCatalog.ID.gpt56Terra: self = .gptTerra
        default: self = .custom(trimmed)
        }
    }

    public var stored: String? {
        switch self {
        case .boardAgent: nil
        case .claudeOpus: Self.claudeOpusModel
        case .gptSol: Self.gptSolModel
        case .claudeSonnet55: ModelCatalog.ID.claudeSonnet55
        case .claudeSonnet: ModelCatalog.ID.claudeSonnet5
        case .claudeHaiku: ModelCatalog.ID.claudeHaiku45
        case .gptTerra: ModelCatalog.ID.gpt56Terra
        case let .custom(id): id
        }
    }

    public var label: String {
        switch self {
        case .boardAgent: "Matches the board"
        case .claudeOpus: "Claude Opus"
        case .gptSol: "GPT-Sol"
        case .claudeSonnet55: "Claude Sonnet 5.5"
        case .claudeSonnet: "Claude Sonnet 5"
        case .claudeHaiku: "Claude Haiku 4.5"
        case .gptTerra: "GPT-5.6 Terra"
        case let .custom(id): id
        }
    }
}

public enum MemoryModelPlan: Sendable, Equatable {
    case claude(model: String)
    /// An OpenAI API key, or else the ChatGPT account with the cap enforced by the client.
    case openAI(model: String)
    /// `nil` means the route's default, or a skip where it has none.
    case authoringRoute(model: String?)

    /// An explicit fixed choice beats the board's agent. On the custom endpoint everything stays on the endpoint; elsewhere a typed id uses the authoring credential.
    /// `choice` defaults to the saved one.
    public static func resolve(settings: VoiceTuningSettings, board: Board?,
                               choice: WorkingMemoryModelChoice? = nil) -> MemoryModelPlan {
        let choice = choice ?? WorkingMemoryModelChoice(stored: settings.workingMemoryModel)
        switch choice {
        case .claudeOpus:
            return .claude(model: WorkingMemoryModelChoice.claudeOpusModel)
        case .gptSol:
            return .openAI(model: WorkingMemoryModelChoice.gptSolModel)
        case .claudeSonnet55, .claudeSonnet, .claudeHaiku:
            return .claude(model: choice.stored!)
        case .gptTerra:
            return .openAI(model: ModelCatalog.ID.gpt56Terra)
        case let .custom(id):
            return .authoringRoute(model: id)
        case .boardAgent:
            if settings.authoringRoute == .customEndpoint {
                let endpoint = settings.authoringModel.trimmingCharacters(in: .whitespacesAndNewlines)
                return .authoringRoute(model: endpoint.isEmpty ? nil : endpoint)
            }
            if case .headless(.codex, _) = board?.target {
                return .openAI(model: WorkingMemoryModelChoice.gptSolModel)
            }
            return .claude(model: WorkingMemoryModelChoice.claudeOpusModel)
        }
    }
}

public struct MemoryRoute: Sendable {
    public var credential: VoiceCredential
    /// `nil` means the route's default, and a skip on routes without one.
    public var model: String?
    public var authorize: ModelCall.Authorize?

    public init(credential: VoiceCredential, model: String?, authorize: ModelCall.Authorize? = nil) {
        self.credential = credential
        self.model = model
        self.authorize = authorize
    }
}
