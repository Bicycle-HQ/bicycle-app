import Foundation
import Base

// Pure, so a test can reach it without the settings window.

// MARK: - A snapshot of stored rows

/// Raw values match `SettingsKit.SettingsDomain`, which CanvasCore does not link.
public enum SettingsArea: String, Sendable, Equatable, CaseIterable {
    case asr
    case tts
    case voiceLLM
    case authoringLLM
    case agent
    case app
}

public struct SettingsRow: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let area: SettingsArea
    public let key: String
    public let value: String

    public init(_ area: SettingsArea, _ key: String, _ value: String) {
        self.area = area
        self.key = key
        self.value = value
    }

    public var description: String { "\(area.rawValue).\(key)=\(value)" }
}

/// Built through the six configs' own `rows`, so a value is read by the same code the app uses.
public struct SettingsSnapshot: Sendable, Equatable {
    private var areas: [SettingsArea: [String: String]]

    public init(settings: VoiceTuningSettings, extraAgentRows: [String: String] = [:]) {
        var agent = AgentConfig(settings).rows
        agent.merge(extraAgentRows) { _, extra in extra }
        areas = [
            .asr: ASRConfig(settings).rows,
            .tts: TTSConfig(settings).rows,
            .voiceLLM: VoiceLLMConfig(settings).rows,
            .authoringLLM: AuthoringLLMConfig(settings).rows,
            .agent: agent,
            .app: AppConfig(settings).rows,
        ]
    }

    public func rows(_ area: SettingsArea) -> [String: String] { areas[area] ?? [:] }

    public func applying(_ writes: [SettingsRow]) -> SettingsSnapshot {
        var copy = self
        for write in writes { copy.areas[write.area, default: [:]][write.key] = write.value }
        return copy
    }
}

// MARK: - Routes

/// Read from and written to `modelChoice`, `voiceSpeed` and `voiceUsesBicycleDefault`.
public enum ConversationRoute: String, Sendable, Equatable, CaseIterable {
    case bicycleCloud = "saralCloud"
    case claudeAccount
    case chatGPTAccount
    case openAIAPIKey
    case ownEndpoint
    case cursorAccount

    public var displayName: String {
        switch self {
        case .bicycleCloud: return "Bicycle Cloud"
        case .claudeAccount: return "Claude account"
        case .chatGPTAccount: return "ChatGPT account"
        case .openAIAPIKey: return "OpenAI API key"
        case .ownEndpoint: return "Your own endpoint"
        case .cursorAccount: return "Cursor"
        }
    }

    public init(_ snapshot: SettingsSnapshot) {
        let voice = VoiceLLMConfig(rows: snapshot.rows(.voiceLLM))
        let usesBicycle = voice.modelChoice == .customEndpoint ? voice.voiceUsesBicycleDefault : voice.voiceSpeed == .fast
        if usesBicycle {
            self = .bicycleCloud
            return
        }
        switch voice.modelChoice {
        case .claudeHaiku: self = .claudeAccount
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT: self = .chatGPTAccount
        case .gpt41MiniAPI: self = .openAIAPIKey
        case .customEndpoint: self = .ownEndpoint
        case .cursorAgent: self = .cursorAccount
        }
    }

    /// Bicycle Cloud keeps the hosted route underneath as the fallback when Bicycle is unreachable.
    public func writes(over snapshot: SettingsSnapshot) -> [SettingsRow] {
        let current = VoiceLLMConfig(rows: snapshot.rows(.voiceLLM))
        func moving(to choice: VoiceModelChoice) -> [SettingsRow] {
            var rows = [SettingsRow(.voiceLLM, "modelChoice", choice.rawValue)]
            if choice != current.modelChoice { rows.append(SettingsRow(.voiceLLM, "voiceModelOverride", "")) }
            return rows
        }
        let ownSubscription = SettingsRow(.voiceLLM, "voiceSpeed", SpeedMode.ownSubscription.rawValue)
        switch self {
        case .bicycleCloud:
            return current.modelChoice == .customEndpoint
                ? [SettingsRow(.voiceLLM, "voiceUsesSaralDefault", "true")]
                : [SettingsRow(.voiceLLM, "voiceSpeed", SpeedMode.fast.rawValue)]
        case .claudeAccount:
            return moving(to: .claudeHaiku) + [ownSubscription]
        case .chatGPTAccount:
            let choice = current.modelChoice.usesChatGPTSubscription ? current.modelChoice : .gpt54MiniChatGPT
            return moving(to: choice) + [ownSubscription]
        case .openAIAPIKey:
            return moving(to: .gpt41MiniAPI) + [ownSubscription]
        case .ownEndpoint:
            return moving(to: .customEndpoint) + [SettingsRow(.voiceLLM, "voiceUsesSaralDefault", "false")]
        case .cursorAccount:
            return moving(to: .cursorAgent) + [ownSubscription]
        }
    }
}

/// Read from and written to `authoringRoute`, `authoringSpeed` and `authoringUsesBicycleDefault`.
public enum IslandRoute: String, Sendable, Equatable, CaseIterable {
    case bicycleCloud = "saralCloud"
    case claudeAccount
    case chatGPTAccount
    case ownEndpoint

    public var displayName: String {
        switch self {
        case .bicycleCloud: return "Bicycle Cloud"
        case .claudeAccount: return "Claude account"
        case .chatGPTAccount: return "ChatGPT account"
        case .ownEndpoint: return "Your own endpoint"
        }
    }

    public init(_ snapshot: SettingsSnapshot) {
        let card = AuthoringLLMConfig(rows: snapshot.rows(.authoringLLM))
        let usesBicycle = card.authoringRoute == .customEndpoint
            ? card.authoringUsesBicycleDefault : card.authoringSpeed == .fast
        if usesBicycle {
            self = .bicycleCloud
            return
        }
        switch card.authoringRoute {
        case .claudeAccount: self = .claudeAccount
        case .chatGPTAccount: self = .chatGPTAccount
        case .customEndpoint: self = .ownEndpoint
        }
    }

    public func writes(over snapshot: SettingsSnapshot) -> [SettingsRow] {
        let current = AuthoringLLMConfig(rows: snapshot.rows(.authoringLLM))
        func moving(to route: AuthoringRoute) -> [SettingsRow] {
            var rows = [SettingsRow(.authoringLLM, "authoringRoute", route.rawValue)]
            if route != current.authoringRoute {
                rows.append(SettingsRow(.authoringLLM, "authoringModel", route.defaultModel ?? ""))
            }
            return rows
        }
        let ownSubscription = SettingsRow(.authoringLLM, "authoringSpeed", SpeedMode.ownSubscription.rawValue)
        switch self {
        case .bicycleCloud:
            return current.authoringRoute == .customEndpoint
                ? [SettingsRow(.authoringLLM, "authoringUsesSaralDefault", "true")]
                : [SettingsRow(.authoringLLM, "authoringSpeed", SpeedMode.fast.rawValue)]
        case .claudeAccount:
            return moving(to: .claudeAccount) + [ownSubscription]
        case .chatGPTAccount:
            return moving(to: .chatGPTAccount) + [ownSubscription]
        case .ownEndpoint:
            return moving(to: .customEndpoint) + [SettingsRow(.authoringLLM, "authoringUsesSaralDefault", "false")]
        }
    }
}

/// The System 1 provider, stored under the keys `SystemOneConfiguration` reads.
public enum DecisionRoute: String, Sendable, Equatable, CaseIterable {
    case bicycleCloud = "saralCloud"
    case ownEndpoint

    public static let storageKey = "systemOneProvider"
    public static let endpointKey = "systemOneEndpoint"
    public static let modelKey = "systemOneModel"

    public var displayName: String {
        switch self {
        case .bicycleCloud: return "Bicycle Cloud"
        case .ownEndpoint: return "Your own endpoint"
        }
    }

    public var storedValue: String {
        switch self {
        case .bicycleCloud: return "canvasDefault"
        case .ownEndpoint: return "custom"
        }
    }

    public init(stored: String?) {
        self = stored == DecisionRoute.ownEndpoint.storedValue ? .ownEndpoint : .bicycleCloud
    }

    public init(_ snapshot: SettingsSnapshot) {
        self.init(stored: snapshot.rows(.agent)[Self.storageKey])
    }
}

// MARK: - Presets

/// A preset controls these eight settings.
public struct PresetControlledSettings: Sendable, Equatable {
    public var recognition: ASRModelChoice
    public var voiceEngine: TTSEngineChoice
    public var conversation: ConversationRoute
    public var islands: IslandRoute
    public var decisions: DecisionRoute
    public var asksBeforeEveryDispatch: Bool
    public var unsureBand: UnsureBandChoice
    public var automaticModelSelection: Bool

    public init(recognition: ASRModelChoice, voiceEngine: TTSEngineChoice, conversation: ConversationRoute,
                islands: IslandRoute, decisions: DecisionRoute, asksBeforeEveryDispatch: Bool,
                unsureBand: UnsureBandChoice, automaticModelSelection: Bool) {
        self.recognition = recognition
        self.voiceEngine = voiceEngine
        self.conversation = conversation
        self.islands = islands
        self.decisions = decisions
        self.asksBeforeEveryDispatch = asksBeforeEveryDispatch
        self.unsureBand = unsureBand
        self.automaticModelSelection = automaticModelSelection
    }

    public init(_ base: PresetControlledSettings, unsureBand: UnsureBandChoice) {
        self = base
        self.unsureBand = unsureBand
    }

    public init(_ snapshot: SettingsSnapshot) {
        let agentRows = snapshot.rows(.agent)
        let agent = AgentConfig(rows: agentRows)
        self.init(
            recognition: ASRConfig(rows: snapshot.rows(.asr)).asrModel,
            voiceEngine: TTSConfig(rows: snapshot.rows(.tts)).ttsEngine,
            conversation: ConversationRoute(snapshot),
            islands: IslandRoute(snapshot),
            decisions: DecisionRoute(snapshot),
            asksBeforeEveryDispatch: agent.dispatchPolicy.asksBeforeEveryDispatch,
            unsureBand: UnsureBandChoice(stored: agentRows[UnsureBandChoice.storageKey]),
            automaticModelSelection: agent.backgroundModelRoutingMode == .automatic)
    }

    /// The voice id is resolved for the engine, so a PocketTTS pack id is never sent to Bicycle.
    public func writes(over snapshot: SettingsSnapshot) -> [SettingsRow] {
        let voice = TTSConfig(rows: snapshot.rows(.tts)).ttsVoice
        return [
            SettingsRow(.asr, "asrModel", recognition.rawValue),
            SettingsRow(.tts, "ttsEngine", voiceEngine.rawValue),
            SettingsRow(.tts, "ttsVoice", voiceEngine == .bicycle
                        ? BicycleCloudVoice.resolve(voice) : PocketTTSVoice.resolve(voice)),
        ]
            + conversation.writes(over: snapshot)
            + islands.writes(over: snapshot)
            + [
                SettingsRow(.agent, DecisionRoute.storageKey, decisions.storedValue),
                SettingsRow(.agent, "dispatchPolicy",
                            DispatchPolicy(asksBeforeEveryDispatch: asksBeforeEveryDispatch).rawValue),
                SettingsRow(.agent, UnsureBandChoice.storageKey, unsureBand.rawValue),
                SettingsRow(.agent, "backgroundModelRoutingMode",
                            (automaticModelSelection ? BackgroundModelRoutingMode.automatic : .manual).rawValue),
            ]
    }
}

public enum SettingsPreset: String, Sendable, Equatable, CaseIterable {
    case fastest
    case balanced
    case `private`
    case custom

    public var displayName: String {
        switch self {
        case .fastest: return "Cloud"
        case .balanced: return "Balanced"
        case .private: return "Private"
        case .custom: return "Custom"
        }
    }

    /// Custom is only ever arrived at.
    public static let choosable: [SettingsPreset] = [.fastest, .balanced, .private]

    public var values: PresetControlledSettings? {
        switch self {
        case .fastest:
            return PresetControlledSettings(
                recognition: .bicycleCloud, voiceEngine: .bicycle, conversation: .bicycleCloud, islands: .bicycleCloud,
                decisions: .bicycleCloud, asksBeforeEveryDispatch: false, unsureBand: .send,
                automaticModelSelection: true)
        case .balanced:
            return PresetControlledSettings(
                recognition: .bicycleCloud, voiceEngine: .bicycle, conversation: .bicycleCloud, islands: .bicycleCloud,
                decisions: .bicycleCloud, asksBeforeEveryDispatch: false, unsureBand: .answer,
                automaticModelSelection: true)
        case .private:
            return PresetControlledSettings(
                recognition: .eou, voiceEngine: .pocket, conversation: .ownEndpoint, islands: .ownEndpoint,
                decisions: .ownEndpoint, asksBeforeEveryDispatch: true, unsureBand: .answer,
                automaticModelSelection: false)
        case .custom:
            return nil
        }
    }

    public func writes(over snapshot: SettingsSnapshot) -> [SettingsRow] {
        values?.writes(over: snapshot) ?? []
    }

    public static func matching(_ snapshot: SettingsSnapshot) -> SettingsPreset {
        let current = PresetControlledSettings(snapshot)
        return choosable.first { $0.values == current } ?? .custom
    }
}

public struct OwnEndpointGaps: Sendable, Equatable {
    public var conversation: Bool
    public var islands: Bool
    public var decisions: Bool

    public init(conversation: Bool, islands: Bool, decisions: Bool) {
        self.conversation = conversation
        self.islands = islands
        self.decisions = decisions
    }

    /// The conversation lane falls back to the islands host, so it lacks one only when both are empty.
    public init(_ snapshot: SettingsSnapshot) {
        func blank(_ value: String?) -> Bool {
            (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let voiceHost = VoiceLLMConfig(rows: snapshot.rows(.voiceLLM)).voiceEndpointBaseURL
        let cardHost = AuthoringLLMConfig(rows: snapshot.rows(.authoringLLM)).authoringEndpointBaseURL
        self.init(
            conversation: ConversationRoute(snapshot) == .ownEndpoint && blank(voiceHost) && blank(cardHost),
            islands: IslandRoute(snapshot) == .ownEndpoint && blank(cardHost),
            decisions: DecisionRoute(snapshot) == .ownEndpoint
                && blank(snapshot.rows(.agent)[DecisionRoute.endpointKey]))
    }

    public var isEmpty: Bool { !conversation && !islands && !decisions }
}

// MARK: - Ask before every dispatch

extension DispatchPolicy {
    /// `agentDecides` dispatches exactly as `confirmWrites` does, so it reads as off.
    public var asksBeforeEveryDispatch: Bool { self == .confirmEverything }

    public init(asksBeforeEveryDispatch: Bool) {
        self = asksBeforeEveryDispatch ? .confirmEverything : .confirmWrites
    }
}

// MARK: - The unsure band

// MARK: - Permission levels

/// Three levels, each one Claude permission mode and one Codex sandbox.
public enum PermissionLevel: String, Sendable, Equatable, CaseIterable {
    case readOnly
    case editAndRun
    case anything

    public static let storageKey = "permissionLevel"

    public var displayName: String {
        switch self {
        case .readOnly: return "Read only"
        case .editAndRun: return "Edit and run commands"
        case .anything: return "Anything"
        }
    }

    public var consequence: String {
        switch self {
        case .readOnly: return "It asks before editing a file or running a command."
        case .editAndRun: return "It edits files and runs commands, and asks when a step needs more access."
        case .anything: return "It never stops to ask. Use it only on a folder you can restore."
        }
    }

    public var claudeMode: BackgroundPermissionMode {
        switch self {
        case .readOnly: return .plan
        case .editAndRun: return .auto
        case .anything: return .bypass
        }
    }

    public var codexSandbox: CodexSandboxMode {
        switch self {
        case .readOnly: return .readOnly
        case .editAndRun: return .workspaceWrite
        case .anything: return .dangerFullAccess
        }
    }

    init?(claudeMode: BackgroundPermissionMode) {
        guard let level = Self.allCases.first(where: { $0.claudeMode == claudeMode }) else { return nil }
        self = level
    }

    init?(codexSandbox: CodexSandboxMode) {
        guard let level = Self.allCases.first(where: { $0.codexSandbox == codexSandbox }) else { return nil }
        self = level
    }
}

/// A `nil` override means "use the level"; the runners still read `backgroundPermissionMode` and `codexSandbox`.
public struct BackgroundPermissions: Sendable, Equatable {
    public static let claudeOverrideKey = "claudePermissionOverride"
    public static let codexOverrideKey = "codexSandboxOverride"
    public static let useLevel = "level"

    public var level: PermissionLevel
    public var claudeOverride: BackgroundPermissionMode?
    public var codexOverride: CodexSandboxMode?

    public init(level: PermissionLevel, claudeOverride: BackgroundPermissionMode?, codexOverride: CodexSandboxMode?) {
        self.level = level
        self.claudeOverride = claudeOverride
        self.codexOverride = codexOverride
    }

    public var claudeMode: BackgroundPermissionMode { claudeOverride ?? level.claudeMode }
    public var codexSandbox: CodexSandboxMode { codexOverride ?? level.codexSandbox }

    /// Without a stored level, the level comes from Claude's mode alone: absent/`auto` is Edit and
    /// run, `plan` Read only, `bypass` Anything. Another mode stays as that harness's override.
    public init(agentRows rows: [String: String]) {
        if let level = rows[PermissionLevel.storageKey].flatMap(PermissionLevel.init(rawValue:)) {
            self.init(level: level,
                      claudeOverride: rows[Self.claudeOverrideKey].flatMap(BackgroundPermissionMode.init(rawValue:)),
                      codexOverride: rows[Self.codexOverrideKey].flatMap(CodexSandboxMode.init(rawValue:)))
            return
        }
        let defaults = AgentConfig()
        let claude = rows["backgroundPermissionMode"].flatMap(BackgroundPermissionMode.init(rawValue:))
            ?? defaults.backgroundPermissionMode
        let codex = rows["codexSandbox"].flatMap(CodexSandboxMode.init(rawValue:))
            .flatMap { $0 == defaults.codexSandbox ? nil : $0 }
        let level = PermissionLevel(claudeMode: claude) ?? .editAndRun
        self.init(level: level,
                  claudeOverride: claude == level.claudeMode ? nil : claude,
                  codexOverride: codex == level.codexSandbox ? nil : codex)
    }

    /// `nil` once a level is stored, so it runs once and never overwrites a chosen level.
    public static func migration(agentRows rows: [String: String]) -> [String: String]? {
        guard rows[PermissionLevel.storageKey] == nil else { return nil }
        return BackgroundPermissions(agentRows: rows).agentRows
    }

    public var agentRows: [String: String] {
        [
            PermissionLevel.storageKey: level.rawValue,
            Self.claudeOverrideKey: claudeOverride?.rawValue ?? Self.useLevel,
            Self.codexOverrideKey: codexOverride?.rawValue ?? Self.useLevel,
            "backgroundPermissionMode": claudeMode.rawValue,
            "codexSandbox": codexSandbox.rawValue,
        ]
    }
}
