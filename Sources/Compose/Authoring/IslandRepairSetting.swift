import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// The "Island repair" setting: which model, if any, repairs an island with an undefined name or structural error and writes its follow-up questions. Unshown statements are always fixed in code first.
public enum IslandRepairMode: String, Sendable, CaseIterable, Hashable {
    /// No model repair and no follow-up questions.
    case off
    /// The default: Claude board → Claude Sonnet, Codex board → GPT-5.6 Terra, else whichever account is connected (Claude first), else the author's model.
    case boardHarness = "default"
    /// The model that wrote the island.
    case authorModel = "author"
    case claude
    case chatGPT = "chatgpt"

    public init(stored: String?) {
        let trimmed = stored?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self = IslandRepairMode(rawValue: trimmed) ?? .boardHarness
    }

    public var label: String {
        switch self {
        case .off: "Off"
        case .boardHarness: "Default (follows the board's harness)"
        case .authorModel: "Fix in code, then the same model as the author"
        case .claude: "Fix in code, then Claude"
        case .chatGPT: "Fix in code, then ChatGPT"
        }
    }
}

/// Rows in the `app` domain, read like `UnsureBandChoice`.
public struct IslandRepairSetting: Sendable, Equatable {
    public static let modeKey = "islandRepairMode"
    public static let claudeModelKey = "islandRepairClaudeModel"
    public static let chatGPTModelKey = "islandRepairChatGPTModel"
    public static let storageKeys = [modeKey, claudeModelKey, chatGPTModelKey]

    public var mode: IslandRepairMode
    public var claudeModel: String
    public var chatGPTModel: String

    public init(mode: IslandRepairMode = .boardHarness,
                claudeModel: String = ModelCatalog.Role.islandRepairClaude,
                chatGPTModel: String = ModelCatalog.Role.islandRepairChatGPT) {
        self.mode = mode
        self.claudeModel = claudeModel
        self.chatGPTModel = chatGPTModel
    }

    /// Absent or empty rows are the defaults.
    public init(rows: [String: String]) {
        func model(_ key: String, _ fallback: String) -> String {
            let value = rows[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? fallback : value
        }
        self.init(mode: IslandRepairMode(stored: rows[Self.modeKey]),
                  claudeModel: model(Self.claudeModelKey, ModelCatalog.Role.islandRepairClaude),
                  chatGPTModel: model(Self.chatGPTModelKey, ModelCatalog.Role.islandRepairChatGPT))
    }

    public var rows: [String: String] {
        [Self.modeKey: mode.rawValue, Self.claudeModelKey: claudeModel, Self.chatGPTModelKey: chatGPTModel]
    }
}

public enum IslandRepairPlan: Sendable, Equatable {
    case off
    case authorModel
    case claude(model: String)
    case chatGPT(model: String)

    /// An account choice with no account connected falls back to the author's model, not the other account.
    public static func resolve(_ setting: IslandRepairSetting, harness: HarnessID,
                               claudeConnected: Bool, chatGPTConnected: Bool) -> IslandRepairPlan {
        let claude: IslandRepairPlan = .claude(model: ModelCatalog.Role.islandRepairClaude)
        let chatGPT: IslandRepairPlan = .chatGPT(model: ModelCatalog.Role.islandRepairChatGPT)
        switch setting.mode {
        case .off: return .off
        case .authorModel: return .authorModel
        case .claude: return claudeConnected ? .claude(model: setting.claudeModel) : .authorModel
        case .chatGPT: return chatGPTConnected ? .chatGPT(model: setting.chatGPTModel) : .authorModel
        case .boardHarness:
            if harness == .claude { return claudeConnected ? claude : .authorModel }
            if harness == .codex { return chatGPTConnected ? chatGPT : .authorModel }
            if claudeConnected { return claude }
            if chatGPTConnected { return chatGPT }
            return .authorModel
        }
    }
}

extension IslandRepairPlan {
    /// A board with no headless agent is a Claude Code session.
    @MainActor
    public static func route(_ setting: IslandRepairSetting, board: Board?,
                              accounts: some RouteAccounts) async -> AuthoringCoordinator.RepairRoute {
        let harness: Board.Agent
        if case let .headless(agent, _) = board?.target { harness = agent } else { harness = .claude }
        let claude = accounts.claudeSubscription()
        let chatGPTConnected = await accounts.chatGPTConnected()
        let plan = resolve(setting, harness: harness,
                           claudeConnected: claude != nil,
                           chatGPTConnected: chatGPTConnected)
        switch plan {
        case .off: return .off
        case .authorModel: return .authorModel
        case let .claude(model):
            guard let claude else { return .authorModel }
            return .route(ModelFallbackRoute(
                route: AuthoringRoute.claudeAccount.rawValue, credential: claude,
                model: model, authorize: nil))
        case let .chatGPT(model):
            return .route(ModelFallbackRoute(
                route: AuthoringRoute.chatGPTAccount.rawValue,
                credential: VoiceCredential(kind: .chatGPTSubscription, token: ""),
                model: model,
                authorize: accounts.chatGPTAuthorize))
        }
    }
}
