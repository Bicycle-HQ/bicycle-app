import Foundation
import Base

/// ASR, TTS, voice LLM, authoring LLM and background agent each have their own config. Field names
/// are storage keys; each field parses alone, so an unreadable value costs only that value.

private func value<T: RawRepresentable>(_ rows: [String: String], _ key: String,
                                        _ fallback: T) -> T where T.RawValue == String {
    guard let raw = rows[key], let parsed = T(rawValue: raw) else { return fallback }
    return parsed
}

private func value(_ rows: [String: String], _ key: String, _ fallback: Bool) -> Bool {
    guard let raw = rows[key] else { return fallback }
    switch raw.lowercased() {
    case "true", "1", "yes": return true
    case "false", "0", "no": return false
    default: return fallback
    }
}

private func value(_ rows: [String: String], _ key: String, _ fallback: Int) -> Int {
    rows[key].flatMap(Int.init) ?? fallback
}

// MARK: - Speech in

public struct ASRConfig: Sendable, Equatable {
    public static let fieldNames = [
        "asrModel", "streamingChunkSize", "nemotronChunkSize", "nemotronLanguage", "asrPlacement", "echoCanceller",
    ]

    public let asrModel: ASRModelChoice
    /// Three separate downloads: the audio shape is compiled into each graph.
    public let streamingChunkSize: StreamingChunkSizeChoice
    public let nemotronChunkSize: NemotronChunkSizeChoice
    public let nemotronLanguage: NemotronLanguageChoice
    /// Only for the streaming model; sliding-window Parakeet uses FluidAudio's Neural Engine default.
    public let asrPlacement: ASRPlacementChoice
    public let echoCanceller: EchoCancellerChoice

    public init(asrModel: ASRModelChoice = .parakeet,
                streamingChunkSize: StreamingChunkSizeChoice = .ms160,
                nemotronChunkSize: NemotronChunkSizeChoice = .ms2240,
                nemotronLanguage: NemotronLanguageChoice = .automatic,
                asrPlacement: ASRPlacementChoice = .neuralEngine,
                echoCanceller: EchoCancellerChoice = .apple) {
        self.asrModel = asrModel
        self.streamingChunkSize = streamingChunkSize
        self.nemotronChunkSize = nemotronChunkSize
        self.nemotronLanguage = nemotronLanguage
        self.asrPlacement = asrPlacement
        self.echoCanceller = echoCanceller
    }

    public init(_ settings: VoiceTuningSettings) {
        self.init(asrModel: settings.asrModel,
                  streamingChunkSize: settings.streamingChunkSize,
                  nemotronChunkSize: settings.nemotronChunkSize,
                  nemotronLanguage: settings.nemotronLanguage,
                  asrPlacement: settings.asrPlacement,
                  echoCanceller: settings.echoCanceller)
    }

    public init(rows: [String: String]) {
        self.init(asrModel: value(rows, "asrModel", ASRModelChoice.parakeet),
                  streamingChunkSize: value(rows, "streamingChunkSize",
                                            StreamingChunkSizeChoice.ms160),
                  nemotronChunkSize: value(rows, "nemotronChunkSize",
                                            NemotronChunkSizeChoice.ms2240),
                  nemotronLanguage: value(rows, "nemotronLanguage",
                                           NemotronLanguageChoice.automatic),
                  asrPlacement: value(rows, "asrPlacement", ASRPlacementChoice.neuralEngine),
                  echoCanceller: value(rows, "echoCanceller", EchoCancellerChoice.apple))
    }

    public var rows: [String: String] {
        [
            "asrModel": asrModel.rawValue,
            "streamingChunkSize": streamingChunkSize.rawValue,
            "nemotronChunkSize": nemotronChunkSize.rawValue,
            "nemotronLanguage": nemotronLanguage.rawValue,
            "asrPlacement": asrPlacement.rawValue,
            "echoCanceller": echoCanceller.rawValue,
        ]
    }
}

// MARK: - Speech out

public struct TTSConfig: Sendable, Equatable {
    public static let fieldNames = [
        "ttsEngine", "ttsVoice", "ttsPlacement", "speechGranularity", "firstChunkCharacters",
    ]

    public let ttsEngine: TTSEngineChoice
    /// A pack filename, resolved on the way in so a missing pack becomes the default rather than a failed load mid-reply.
    public let ttsVoice: String
    /// Only meaningful for PocketTTS; the system voice is not a CoreML model.
    public let ttsPlacement: TTSPlacementChoice
    public let speechGranularity: SpeechGranularity
    public let firstChunkCharacters: Int

    public init(ttsEngine: TTSEngineChoice = .system,
                ttsVoice: String = PocketTTSVoice.defaultID,
                ttsPlacement: TTSPlacementChoice = .neuralEngine,
                speechGranularity: SpeechGranularity = .adaptive,
                firstChunkCharacters: Int = 80) {
        self.ttsEngine = ttsEngine
        self.ttsVoice = ttsEngine == .bicycle ? BicycleCloudVoice.resolve(ttsVoice) : PocketTTSVoice.resolve(ttsVoice)
        self.ttsPlacement = ttsPlacement
        self.speechGranularity = speechGranularity
        self.firstChunkCharacters = firstChunkCharacters
    }

    public init(_ settings: VoiceTuningSettings) {
        self.init(ttsEngine: settings.ttsEngine,
                  ttsVoice: settings.ttsVoice,
                  ttsPlacement: settings.ttsPlacement,
                  speechGranularity: settings.speechGranularity,
                  firstChunkCharacters: settings.firstChunkCharacters)
    }

    public init(rows: [String: String]) {
        self.init(ttsEngine: value(rows, "ttsEngine", TTSEngineChoice.system),
                  ttsVoice: rows["ttsVoice"] ?? PocketTTSVoice.defaultID,
                  ttsPlacement: value(rows, "ttsPlacement", TTSPlacementChoice.neuralEngine),
                  speechGranularity: value(rows, "speechGranularity", SpeechGranularity.adaptive),
                  firstChunkCharacters: value(rows, "firstChunkCharacters", 80))
    }

    public var rows: [String: String] {
        [
            "ttsEngine": ttsEngine.rawValue,
            "ttsVoice": ttsVoice,
            "ttsPlacement": ttsPlacement.rawValue,
            "speechGranularity": speechGranularity.rawValue,
            "firstChunkCharacters": String(firstChunkCharacters),
        ]
    }
}

// MARK: - The two model lanes

public struct VoiceLLMConfig: Sendable, Equatable {
    public static let fieldNames = [
        "modelChoice", "voiceEndpointModel", "voiceModelOverride",
        "voiceEndpointBaseURL", "voiceEndpointEffort", "voiceSpeed", "voiceUsesSaralDefault", "voiceImageModels",
    ]

    public let modelChoice: VoiceModelChoice
    public let voiceEndpointModel: String
    /// Empty means the route's own pin.
    public let voiceModelOverride: String
    public let voiceEndpointBaseURL: String
    public let voiceEndpointEffort: EndpointReasoningEffort
    public let voiceSpeed: SpeedMode
    public let voiceUsesBicycleDefault: Bool
    public let voiceImageModels: String

    public init(modelChoice: VoiceModelChoice = .claudeHaiku,
                voiceEndpointModel: String = "",
                voiceModelOverride: String = "",
                voiceEndpointBaseURL: String = "",
                voiceEndpointEffort: EndpointReasoningEffort = .low,
                voiceSpeed: SpeedMode = .fast,
                voiceUsesBicycleDefault: Bool = false,
                voiceImageModels: String = "") {
        self.modelChoice = modelChoice
        self.voiceEndpointModel = voiceEndpointModel
        self.voiceModelOverride = voiceModelOverride
        self.voiceEndpointBaseURL = voiceEndpointBaseURL
        self.voiceEndpointEffort = voiceEndpointEffort
        self.voiceSpeed = voiceSpeed
        self.voiceUsesBicycleDefault = voiceUsesBicycleDefault
        self.voiceImageModels = voiceImageModels
    }

    public init(_ settings: VoiceTuningSettings) {
        self.init(modelChoice: settings.modelChoice,
                  voiceEndpointModel: settings.voiceEndpointModel,
                  voiceModelOverride: settings.voiceModelOverride,
                  voiceEndpointBaseURL: settings.voiceEndpointBaseURL,
                  voiceEndpointEffort: settings.voiceEndpointEffort,
                  voiceSpeed: settings.voiceSpeed,
                  voiceUsesBicycleDefault: settings.voiceUsesBicycleDefault,
                  voiceImageModels: settings.voiceImageModels)
    }

    public init(rows: [String: String]) {
        self.init(modelChoice: value(rows, "modelChoice", VoiceModelChoice.claudeHaiku),
                  voiceEndpointModel: rows["voiceEndpointModel"] ?? "",
                  voiceModelOverride: rows["voiceModelOverride"] ?? "",
                  voiceEndpointBaseURL: rows["voiceEndpointBaseURL"] ?? "",
                  voiceEndpointEffort: value(rows, "voiceEndpointEffort",
                                             EndpointReasoningEffort.low),
                  voiceSpeed: value(rows, "voiceSpeed", SpeedMode.fast),
                  voiceUsesBicycleDefault: value(rows, "voiceUsesSaralDefault", false),
                  voiceImageModels: rows["voiceImageModels"] ?? "")
    }

    public var rows: [String: String] {
        [
            "modelChoice": modelChoice.rawValue,
            "voiceEndpointModel": voiceEndpointModel,
            "voiceModelOverride": voiceModelOverride,
            "voiceEndpointBaseURL": voiceEndpointBaseURL,
            "voiceEndpointEffort": voiceEndpointEffort.rawValue,
            "voiceSpeed": voiceSpeed.rawValue,
            "voiceUsesSaralDefault": voiceUsesBicycleDefault ? "true" : "false",
            "voiceImageModels": voiceImageModels,
        ]
    }
}

/// Separate from `VoiceLLMConfig` on purpose: two lanes, two hosts, two keys; one shared type wiped typed model ids.
public struct AuthoringLLMConfig: Sendable, Equatable {
    public static let fieldNames = [
        "authoringEnabled", "authoringRoute", "authoringModel",
        "authoringEndpointBaseURL", "authoringEndpointEffort", "authoringSpeed", "authoringUsesSaralDefault",
    ]

    public let authoringEnabled: Bool
    public let authoringRoute: AuthoringRoute
    public let authoringModel: String
    public let authoringEndpointBaseURL: String
    public let authoringEndpointEffort: EndpointReasoningEffort
    public let authoringSpeed: SpeedMode
    public let authoringUsesBicycleDefault: Bool

    public init(authoringEnabled: Bool = true,
                authoringRoute: AuthoringRoute = .claudeAccount,
                authoringModel: String = VoiceTuningSettings.defaultAuthoringModel,
                authoringEndpointBaseURL: String = "",
                authoringEndpointEffort: EndpointReasoningEffort = .medium,
                authoringSpeed: SpeedMode = .fast,
                authoringUsesBicycleDefault: Bool = false) {
        self.authoringEnabled = authoringEnabled
        self.authoringRoute = authoringRoute
        self.authoringModel = authoringModel
        self.authoringEndpointBaseURL = authoringEndpointBaseURL
        self.authoringEndpointEffort = authoringEndpointEffort
        self.authoringSpeed = authoringSpeed
        self.authoringUsesBicycleDefault = authoringUsesBicycleDefault
    }

    public init(_ settings: VoiceTuningSettings) {
        self.init(authoringEnabled: settings.authoringEnabled,
                  authoringRoute: settings.authoringRoute,
                  authoringModel: settings.authoringModel,
                  authoringEndpointBaseURL: settings.authoringEndpointBaseURL,
                  authoringEndpointEffort: settings.authoringEndpointEffort,
                  authoringSpeed: settings.authoringSpeed,
                  authoringUsesBicycleDefault: settings.authoringUsesBicycleDefault)
    }

    public init(rows: [String: String]) {
        self.init(authoringEnabled: value(rows, "authoringEnabled", true),
                  authoringRoute: value(rows, "authoringRoute", AuthoringRoute.claudeAccount),
                  authoringModel: rows["authoringModel"]
                      ?? VoiceTuningSettings.defaultAuthoringModel,
                  authoringEndpointBaseURL: rows["authoringEndpointBaseURL"] ?? "",
                  authoringEndpointEffort: value(rows, "authoringEndpointEffort",
                                                 EndpointReasoningEffort.medium),
                  authoringSpeed: value(rows, "authoringSpeed", SpeedMode.fast),
                  authoringUsesBicycleDefault: value(rows, "authoringUsesSaralDefault", false))
    }

    public var rows: [String: String] {
        [
            "authoringEnabled": authoringEnabled ? "true" : "false",
            "authoringRoute": authoringRoute.rawValue,
            "authoringModel": authoringModel,
            "authoringEndpointBaseURL": authoringEndpointBaseURL,
            "authoringEndpointEffort": authoringEndpointEffort.rawValue,
            "authoringSpeed": authoringSpeed.rawValue,
            "authoringUsesSaralDefault": authoringUsesBicycleDefault ? "true" : "false",
        ]
    }
}

// MARK: - The background agent

public struct AgentConfig: Sendable, Equatable {
    public static let fieldNames = [
        "lookupModel", "codexLookupModel", "opencodeLookupModel", "piLookupModel", "cursorLookupModel",
        "lookupEffort", "codexLookupEffort", "opencodeLookupEffort", "piLookupEffort", "codexSandbox",
        "backgroundModelRoutingMode", "backgroundPermissionMode", "dispatchPolicy",
    ]

    public let lookupModel: String
    public let codexLookupModel: String
    public let opencodeLookupModel: String
    public let piLookupModel: String
    public let cursorLookupModel: String
    public let lookupEffort: ReasoningEffort
    public let codexLookupEffort: ReasoningEffort
    public let opencodeLookupEffort: ReasoningEffort
    public let piLookupEffort: ReasoningEffort
    public let codexSandbox: CodexSandboxMode
    public let backgroundModelRoutingMode: BackgroundModelRoutingMode
    public let backgroundPermissionMode: BackgroundPermissionMode
    public let dispatchPolicy: DispatchPolicy

    public init(lookupModel: String = VoiceTuningSettings.defaultLookupModel,
                codexLookupModel: String = VoiceTuningSettings.defaultCodexLookupModel,
                opencodeLookupModel: String = "default",
                piLookupModel: String = "default",
                cursorLookupModel: String = VoiceTuningSettings.defaultCursorLookupModel,
                lookupEffort: ReasoningEffort = .modelDefault,
                codexLookupEffort: ReasoningEffort = .modelDefault,
                opencodeLookupEffort: ReasoningEffort = .modelDefault,
                piLookupEffort: ReasoningEffort = .modelDefault,
                codexSandbox: CodexSandboxMode = .inherit,
                backgroundModelRoutingMode: BackgroundModelRoutingMode = .manual,
                backgroundPermissionMode: BackgroundPermissionMode = .auto,
                dispatchPolicy: DispatchPolicy = .confirmWrites) {
        self.lookupModel = lookupModel
        self.codexLookupModel = codexLookupModel
        self.opencodeLookupModel = opencodeLookupModel
        self.piLookupModel = piLookupModel
        self.cursorLookupModel = cursorLookupModel
        self.lookupEffort = lookupEffort
        self.codexLookupEffort = codexLookupEffort
        self.opencodeLookupEffort = opencodeLookupEffort
        self.piLookupEffort = piLookupEffort
        self.codexSandbox = codexSandbox
        self.backgroundModelRoutingMode = backgroundModelRoutingMode
        self.backgroundPermissionMode = backgroundPermissionMode
        self.dispatchPolicy = dispatchPolicy
    }

    public init(_ settings: VoiceTuningSettings) {
        self.init(lookupModel: settings.lookupModel,
                  codexLookupModel: settings.codexLookupModel,
                  opencodeLookupModel: settings.opencodeLookupModel,
                  piLookupModel: settings.piLookupModel,
                  cursorLookupModel: settings.cursorLookupModel,
                  lookupEffort: settings.lookupEffort,
                  codexLookupEffort: settings.codexLookupEffort,
                  opencodeLookupEffort: settings.opencodeLookupEffort,
                  piLookupEffort: settings.piLookupEffort,
                  codexSandbox: settings.codexSandbox,
                  backgroundModelRoutingMode: settings.backgroundModelRoutingMode,
                  backgroundPermissionMode: settings.backgroundPermissionMode,
                  dispatchPolicy: settings.dispatchPolicy)
    }

    public init(rows: [String: String]) {
        self.init(lookupModel: rows["lookupModel"] ?? VoiceTuningSettings.defaultLookupModel,
                  codexLookupModel: rows["codexLookupModel"]
                      ?? VoiceTuningSettings.defaultCodexLookupModel,
                  opencodeLookupModel: rows["opencodeLookupModel"] ?? "default",
                  piLookupModel: rows["piLookupModel"] ?? "default",
                  cursorLookupModel: rows["cursorLookupModel"]
                      ?? VoiceTuningSettings.defaultCursorLookupModel,
                  lookupEffort: value(rows, "lookupEffort", ReasoningEffort.modelDefault),
                  codexLookupEffort: value(rows, "codexLookupEffort", ReasoningEffort.modelDefault),
                  opencodeLookupEffort: value(rows, "opencodeLookupEffort", ReasoningEffort.modelDefault),
                  piLookupEffort: value(rows, "piLookupEffort", ReasoningEffort.modelDefault),
                  codexSandbox: value(rows, "codexSandbox", CodexSandboxMode.inherit),
                  backgroundModelRoutingMode: value(rows, "backgroundModelRoutingMode",
                                                    BackgroundModelRoutingMode.manual),
                  backgroundPermissionMode: value(rows, "backgroundPermissionMode",
                                                  BackgroundPermissionMode.auto),
                  dispatchPolicy: value(rows, "dispatchPolicy", DispatchPolicy.confirmWrites))
    }

    public var rows: [String: String] {
        [
            "lookupModel": lookupModel,
            "codexLookupModel": codexLookupModel,
            "opencodeLookupModel": opencodeLookupModel,
            "piLookupModel": piLookupModel,
            "cursorLookupModel": cursorLookupModel,
            "lookupEffort": lookupEffort.rawValue,
            "codexLookupEffort": codexLookupEffort.rawValue,
            "opencodeLookupEffort": opencodeLookupEffort.rawValue,
            "piLookupEffort": piLookupEffort.rawValue,
            "codexSandbox": codexSandbox.rawValue,
            "backgroundModelRoutingMode": backgroundModelRoutingMode.rawValue,
            "backgroundPermissionMode": backgroundPermissionMode.rawValue,
            "dispatchPolicy": dispatchPolicy.rawValue,
        ]
    }
}

// MARK: - Everything that is not a model element

/// Settings that are not a model element.
public struct AppConfig: Sendable, Equatable {
    public static let fieldNames = [
        "smartTurnEnabled", "smartTurnModelPath", "debugMode",
        "explainBeforeMerge", "explainBeforeImplement",
        "workingMemoryEffort", "workingMemoryModel", "knowledgeBaseEffort",
        "noSpeechTimeoutSeconds",
    ]

    public let smartTurnEnabled: Bool
    public let smartTurnModelPath: String?
    public let debugMode: Bool
    public let noSpeechTimeoutSeconds: Int
    public let explainBeforeMerge: Bool
    public let explainBeforeImplement: Bool
    /// L1 is always on.
    public let workingMemoryEffort: String
    public let workingMemoryModel: String?
    /// Empty is the model's default.
    public let knowledgeBaseEffort: String

    public init(smartTurnEnabled: Bool = false,
                smartTurnModelPath: String? = nil,
                debugMode: Bool = false,
                noSpeechTimeoutSeconds: Int = VoiceTuningSettings.defaultNoSpeechTimeoutSeconds,
                explainBeforeMerge: Bool = false,
                explainBeforeImplement: Bool = false,
                workingMemoryEffort: String = VoiceTuningSettings.defaultWorkingMemoryEffort,
                workingMemoryModel: String? = nil,
                knowledgeBaseEffort: String = VoiceTuningSettings.defaultKnowledgeBaseEffort) {
        self.smartTurnEnabled = smartTurnEnabled
        self.smartTurnModelPath = smartTurnModelPath
        self.debugMode = debugMode
        self.noSpeechTimeoutSeconds = Swift.min(
            Swift.max(noSpeechTimeoutSeconds, VoiceTuningSettings.allowedNoSpeechTimeout.lowerBound),
            VoiceTuningSettings.allowedNoSpeechTimeout.upperBound)
        self.explainBeforeMerge = explainBeforeMerge
        self.explainBeforeImplement = explainBeforeImplement
        self.workingMemoryEffort = workingMemoryEffort
        self.workingMemoryModel = workingMemoryModel
        self.knowledgeBaseEffort = knowledgeBaseEffort
    }

    public init(_ settings: VoiceTuningSettings) {
        self.init(smartTurnEnabled: settings.smartTurnEnabled,
                  smartTurnModelPath: settings.smartTurnModelPath,
                  debugMode: settings.debugMode,
                  noSpeechTimeoutSeconds: settings.noSpeechTimeoutSeconds,
                  explainBeforeMerge: settings.explainBeforeMerge,
                  explainBeforeImplement: settings.explainBeforeImplement,
                  workingMemoryEffort: settings.workingMemoryEffort,
                  workingMemoryModel: settings.workingMemoryModel,
                  knowledgeBaseEffort: settings.knowledgeBaseEffort)
    }

    public init(rows: [String: String]) {
        // Absent and empty both mean no path, as `VoiceTuningSettings` collapses them.
        let path = rows["smartTurnModelPath"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let memoryModel = rows["workingMemoryModel"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let memoryEffort = rows["workingMemoryEffort"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(smartTurnEnabled: value(rows, "smartTurnEnabled", false),
                  smartTurnModelPath: (path?.isEmpty ?? true) ? nil : path,
                  debugMode: value(rows, "debugMode", false),
                  noSpeechTimeoutSeconds: value(
                      rows, "noSpeechTimeoutSeconds",
                      VoiceTuningSettings.defaultNoSpeechTimeoutSeconds),
                  explainBeforeMerge: value(rows, "explainBeforeMerge", false),
                  explainBeforeImplement: value(rows, "explainBeforeImplement", false),
                  workingMemoryEffort: memoryEffort.flatMap { $0.isEmpty ? nil : $0 }
                      ?? VoiceTuningSettings.defaultWorkingMemoryEffort,
                  workingMemoryModel: memoryModel.flatMap { $0.isEmpty ? nil : $0 },
                  // Absent is the default; a stored empty string is "Model default".
                  knowledgeBaseEffort: rows["knowledgeBaseEffort"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                      ?? VoiceTuningSettings.defaultKnowledgeBaseEffort)
    }

    public var rows: [String: String] {
        [
            "smartTurnEnabled": smartTurnEnabled ? "true" : "false",
            "smartTurnModelPath": smartTurnModelPath ?? "",
            "debugMode": debugMode ? "true" : "false",
            "noSpeechTimeoutSeconds": String(noSpeechTimeoutSeconds),
            "explainBeforeMerge": explainBeforeMerge ? "true" : "false",
            "explainBeforeImplement": explainBeforeImplement ? "true" : "false",
            "workingMemoryEffort": workingMemoryEffort,
            "workingMemoryModel": workingMemoryModel ?? "",
            "knowledgeBaseEffort": knowledgeBaseEffort,
        ]
    }
}

// MARK: - Assembly

extension VoiceTuningSettings {
    /// Names every field explicitly: an omitted defaulted parameter compiles and silently resets that field on the next read.
    public init(asr: ASRConfig, tts: TTSConfig, voiceLLM: VoiceLLMConfig,
                authoringLLM: AuthoringLLMConfig, agent: AgentConfig, app: AppConfig) {
        self.init(
            firstChunkCharacters: tts.firstChunkCharacters,
            asrModel: asr.asrModel,
            streamingChunkSize: asr.streamingChunkSize,
            nemotronChunkSize: asr.nemotronChunkSize,
            nemotronLanguage: asr.nemotronLanguage,
            ttsPlacement: tts.ttsPlacement,
            asrPlacement: asr.asrPlacement,
            ttsEngine: tts.ttsEngine,
            ttsVoice: tts.ttsVoice,
            modelChoice: voiceLLM.modelChoice,
            speechGranularity: tts.speechGranularity,
            smartTurnEnabled: app.smartTurnEnabled,
            smartTurnModelPath: app.smartTurnModelPath,
            debugMode: app.debugMode,
            noSpeechTimeoutSeconds: app.noSpeechTimeoutSeconds,
            dispatchPolicy: agent.dispatchPolicy,
            echoCanceller: asr.echoCanceller,
            backgroundPermissionMode: agent.backgroundPermissionMode,
            authoringEnabled: authoringLLM.authoringEnabled,
            explainBeforeMerge: app.explainBeforeMerge,
            explainBeforeImplement: app.explainBeforeImplement,
            authoringRoute: authoringLLM.authoringRoute,
            authoringModel: authoringLLM.authoringModel,
            authoringEndpointBaseURL: authoringLLM.authoringEndpointBaseURL,
            voiceEndpointModel: voiceLLM.voiceEndpointModel,
            voiceModelOverride: voiceLLM.voiceModelOverride,
            voiceSpeed: voiceLLM.voiceSpeed,
            authoringSpeed: authoringLLM.authoringSpeed,
            voiceUsesBicycleDefault: voiceLLM.voiceUsesBicycleDefault,
            voiceImageModels: voiceLLM.voiceImageModels,
            authoringUsesBicycleDefault: authoringLLM.authoringUsesBicycleDefault,
            voiceEndpointBaseURL: voiceLLM.voiceEndpointBaseURL,
            voiceEndpointEffort: voiceLLM.voiceEndpointEffort,
            authoringEndpointEffort: authoringLLM.authoringEndpointEffort,
            lookupModel: agent.lookupModel,
            codexLookupModel: agent.codexLookupModel,
            opencodeLookupModel: agent.opencodeLookupModel,
            piLookupModel: agent.piLookupModel,
            cursorLookupModel: agent.cursorLookupModel,
            lookupEffort: agent.lookupEffort,
            codexLookupEffort: agent.codexLookupEffort,
            opencodeLookupEffort: agent.opencodeLookupEffort,
            piLookupEffort: agent.piLookupEffort,
            codexSandbox: agent.codexSandbox,
            backgroundModelRoutingMode: agent.backgroundModelRoutingMode,
            workingMemoryEffort: app.workingMemoryEffort,
            workingMemoryModel: app.workingMemoryModel,
            knowledgeBaseEffort: app.knowledgeBaseEffort
        )
    }
}
