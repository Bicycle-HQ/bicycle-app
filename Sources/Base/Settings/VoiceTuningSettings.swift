import Foundation

/// Which streaming ASR model backs live transcription. One model is loaded at a time.
/// `.eou` is English only and decodes fluent wrong text for other languages; `languageConsequence` says so at the picker.
public enum ASRModelChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// FluidAudio's realtime end-of-utterance model, 120M. English only.
    case eou
    /// FluidAudio's Parakeet 0.6B over a sliding window. About 25 languages.
    case parakeet
    case nemotron
    /// Deepgram Flux over `saral.asr.v1`. Only the text is used; Canvas keeps its own turn-taking.
    case bicycleCloud = "saralCloud"

    public var displayName: String {
        switch self {
        case .eou: return "Fast (English only)"
        case .parakeet: return "Parakeet (multilingual)"
        case .nemotron: return "Nemotron (multilingual)"
        case .bicycleCloud: return "Bicycle Cloud"
        }
    }

    public var requiresModelDownload: Bool {
        switch self {
        case .eou, .parakeet, .nemotron: return true
        case .bicycleCloud: return false
        }
    }

    public var languageConsequence: String {
        switch self {
        case .eou:
            return "English only — speaking another language will still produce fluent-looking "
                + "text, just wrong, rather than an error."
        case .parakeet:
            return "Understands around 25 languages."
        case .nemotron:
            return "Broader multilingual streaming recognition; requires an Apple Silicon Mac."
        case .bicycleCloud:
            return "English only. Needs the network: your audio is sent to Bicycle Cloud to be "
                + "transcribed. Nothing to download."
        }
    }
}

/// A fixed language locks Nemotron's vocabulary so a short English command is not emitted in another script.
public enum NemotronLanguageChoice: String, Sendable, Equatable, Codable, CaseIterable {
    case automatic
    case englishUS
    case chineseSimplified
    case japanese
    case french

    public var languageCode: String {
        switch self {
        case .automatic: "auto"
        case .englishUS: "en-US"
        case .chineseSimplified: "zh-CN"
        case .japanese: "ja-JP"
        case .french: "fr-FR"
        }
    }

    public var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .englishUS: "English"
        case .chineseSimplified: "Chinese"
        case .japanese: "Japanese"
        case .french: "French"
        }
    }

    public var consequence: String {
        switch self {
        case .automatic:
            "Nemotron detects the language for each turn; use this for genuinely mixed-language speech."
        default:
            "Locks recognition to \(displayName), preserving its script and improving command-name recognition."
        }
    }

    public var usesForcedPrefix: Bool { self != .automatic }
}

/// Separate from `StreamingChunkSizeChoice`: the two models support different windows and downloads.
public enum NemotronChunkSizeChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// 2.24 s. FluidAudio's default and the compatibility default for existing installs.
    case ms2240
    /// 1.12 s, the window Nemotron was trained with.
    case ms1120
    /// 0.56 s.
    case ms560

    public var milliseconds: Int {
        switch self {
        case .ms2240: return 2_240
        case .ms1120: return 1_120
        case .ms560: return 560
        }
    }

    public var displayName: String {
        switch self {
        case .ms2240: return "2.24 sec"
        case .ms1120: return "1.12 sec"
        case .ms560: return "0.56 sec"
        }
    }

    public var consequence: String {
        switch self {
        case .ms2240:
            return "Best throughput. Words can take longer to appear."
        case .ms1120:
            return "Balances response time and throughput."
        case .ms560:
            return "Fastest updates. Uses the lowest-latency model variant."
        }
    }
}

/// Which engine speaks replies. `.pocket` is a request: when PocketTTS is not ready, the system voice speaks.
public enum TTSEngineChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// `AVSpeechSynthesizer`. Starts in tens of milliseconds.
    case system
    /// PocketTTS on-device. A 939 MB download and a load before first use.
    case pocket
    /// Served through Bicycle; the provider credential stays on the server.
    case bicycle = "saral"

    public var displayName: String {
        switch self {
        case .system: return "System (instant)"
        case .pocket: return "PocketTTS (natural, on-device)"
        case .bicycle: return "Bicycle Cloud (higher quality)"
        }
    }

    public var consequence: String {
        switch self {
        case .system:
            return "Starts speaking immediately. Sounds like a system voice."
        case .pocket:
            return "Sounds more natural. Needs a large one-time download and a "
                + "moment to load; Bicycle falls back to the system voice, and says "
                + "so, whenever PocketTTS is not ready."
        case .bicycle:
            return "Uses higher-quality cloud voices through Bicycle Cloud. It needs an internet "
                + "connection; Bicycle falls back to the system voice if Bicycle Cloud is unavailable."
        }
    }
}

/// How much the background lookup agent may do without asking. `dontAsk` is not offered: it refuses instead of asking.
/// Raw values are persisted; renaming one moves users to a different mode.
public enum BackgroundPermissionMode: String, Sendable, Equatable, Codable, CaseIterable {
    /// `--permission-mode auto`.
    case auto
    /// `--permission-mode acceptEdits`.
    case acceptEdits
    /// `--permission-mode default` (`default` is a Swift keyword).
    case ask
    /// `--permission-mode plan`.
    case plan
    /// `--permission-mode bypassPermissions`.
    case bypass
    /// No flag; the user's own `claude` settings decide.
    case inherit

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .acceptEdits: return "Accept edits"
        case .ask: return "Ask every time"
        case .plan: return "Plan only"
        case .bypass: return "Bypass all prompts"
        case .inherit: return "Inherit your settings"
        }
    }

    public var consequence: String {
        switch self {
        case .auto:
            return "The background agent runs shell commands and edits without asking; "
                + "you are asked only when it escalates."
        case .acceptEdits:
            return "Edits are made without asking; every shell command is still asked aloud."
        case .ask:
            return "Asks before every shell command and edit. The safest, and the slowest — "
                + "one look-up took three minutes across four spoken prompts."
        case .plan:
            return "The agent reads and proposes a plan; it changes nothing on disk."
        case .bypass:
            return "The agent never asks. It can run any command and change any file "
                + "in this directory without a prompt."
        case .inherit:
            return "Your own Claude settings decide; every refused command is asked aloud."
        }
    }

    /// `nil` omits the `--permission-mode` flag.
    public var flagValue: String? {
        switch self {
        case .auto: return "auto"
        case .acceptEdits: return "acceptEdits"
        case .ask: return "default"
        case .plan: return "plan"
        case .bypass: return "bypassPermissions"
        case .inherit: return nil
        }
    }
}

/// Who chooses the model and effort for a background dispatch. `.automatic` asks Jev for a compatible pair.
public enum BackgroundModelRoutingMode: String, Sendable, Equatable, Codable, CaseIterable {
    case manual
    case automatic

    public var displayName: String {
        switch self {
        case .manual: return "Manual"
        case .automatic: return "Automatic"
        }
    }

    public var consequence: String {
        switch self {
        case .manual:
            return "Use your saved model and reasoning effort."
        case .automatic:
            return "Bicycle selects a compatible model and reasoning effort for each task. If automatic selection is unavailable or uncertain, Bicycle uses your saved choices."
        }
    }
}

/// What a Codex lookup may touch. Default `.inherit` sends no `-s`, so codex's own config decides.
/// Codex `exec` has no permission channel: a refused write fails rather than asks.
public enum CodexSandboxMode: String, Sendable, Equatable, Codable, CaseIterable {
    /// No `-s`; `~/.codex/config.toml` decides.
    case inherit
    case readOnly
    case workspaceWrite
    case dangerFullAccess

    public var displayName: String {
        switch self {
        case .inherit: return "Inherit your codex settings"
        case .readOnly: return "Read only"
        case .workspaceWrite: return "Write in this folder"
        case .dangerFullAccess: return "Full access"
        }
    }

    public var consequence: String {
        switch self {
        case .inherit:
            return "Your own codex config decides what the run may touch."
        case .readOnly:
            return "The run can read anything and write nothing — a write fails outright "
                + "rather than being asked about."
        case .workspaceWrite:
            return "The run may change files in this folder. Nothing outside it."
        case .dangerFullAccess:
            return "No sandbox at all: the run may change any file this Mac can, and there "
                + "is no prompt to stop it."
        }
    }

    /// `nil` omits `-s`.
    public var flagValue: String? {
        switch self {
        case .inherit: return nil
        case .readOnly: return "read-only"
        case .workspaceWrite: return "workspace-write"
        case .dangerFullAccess: return "danger-full-access"
        }
    }
}

/// Everything one lookup is dispatched with. Both permission fields, because the verb decides which is read.
public struct DispatchChoice: Sendable, Equatable {
    public var model: String
    public var effort: ReasoningEffort
    public var permissionMode: BackgroundPermissionMode
    public var codexSandbox: CodexSandboxMode

    public init(model: String, effort: ReasoningEffort,
                permissionMode: BackgroundPermissionMode, codexSandbox: CodexSandboxMode) {
        self.model = model
        self.effort = effort
        self.permissionMode = permissionMode
        self.codexSandbox = codexSandbox
    }
}

/// Which account pays for an authoring job. A route, not a model: `authoringModel` stays free text.
public enum AuthoringRoute: String, Sendable, Equatable, Codable, CaseIterable {
    /// A Claude subscription token or Anthropic key, from `.env`.
    case claudeAccount
    /// ChatGPT/Codex subscription; the app target renews the bearer, never stored in CanvasCore.
    case chatGPTAccount
    /// Any OpenAI `chat/completions` host with a key the person supplies.
    case customEndpoint

    public var displayName: String {
        switch self {
        case .claudeAccount: return "Claude account"
        case .chatGPTAccount: return "ChatGPT account"
        case .customEndpoint: return "Custom endpoint"
        }
    }

    /// `nil` on the custom endpoint: another route's id must never reach an unknown host.
    public var defaultModel: String? {
        switch self {
        case .claudeAccount: return VoiceTuningSettings.defaultAuthoringModel
        case .chatGPTAccount: return VoiceTuningSettings.defaultChatGPTAuthoringModel
        case .customEndpoint: return nil
        }
    }

    public var consequence: String {
        switch self {
        case .claudeAccount:
            return "Spends the Claude token in ~/.canvas-mac/.env, whichever model the voice uses."
        case .chatGPTAccount:
            return "Spends the connected ChatGPT subscription."
        case .customEndpoint:
            return "Your host must speak the OpenAI chat/completions API. The whole prompt is "
                + "re-read on every card, because this shape has no prompt cache."
        }
    }

    /// A host can speak chat completions and still fail tool calls, so the endpoint never draws or dispatches.
    public static let toolCallingWarning =
        "It must also be able to make tool calls. Open models vary here, and one that "
        + "cannot will answer fluently and never dispatch, draw, or write a card."
}

/// Which hosted model answers spoken turns. Authentication follows this choice; never spend a different account.
public enum VoiceModelChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// Default for already-connected Claude users.
    case claudeHaiku
    /// OpenAI Responses API, paid by API key.
    case gpt41MiniAPI
    /// ChatGPT/Codex subscription, device-code auth.
    case gpt54MiniChatGPT
    /// ChatGPT/Codex subscription, no reasoning pass.
    case gpt56LunaChatGPT
    /// A person's own `chat/completions` endpoint. `modelID` is empty: the id comes from `voiceEndpointModel`.
    case customEndpoint
    /// Local Cursor CLI (`cursor-agent -p`).
    case cursorAgent

    public var displayName: String {
        switch self {
        case .claudeHaiku: return "Claude Haiku"
        case .gpt41MiniAPI: return "GPT-4.1 mini (API)"
        case .gpt54MiniChatGPT: return "GPT-5.4 mini (ChatGPT)"
        case .gpt56LunaChatGPT: return "GPT-5.6 Luna (ChatGPT)"
        case .customEndpoint: return "Your own endpoint"
        case .cursorAgent: return "Cursor"
        }
    }

    public var modelID: String {
        switch self {
        case .claudeHaiku: return ModelCatalog.Role.voiceClaude
        case .gpt41MiniAPI: return ModelCatalog.Role.voiceOpenAIAPI
        case .gpt54MiniChatGPT: return ModelCatalog.Role.voiceChatGPTMini
        case .gpt56LunaChatGPT: return ModelCatalog.Role.voiceChatGPTLuna
        case .customEndpoint: return ""
        case .cursorAgent: return ModelCatalog.Role.voiceCursor
        }
    }

    public var usesChatGPTSubscription: Bool {
        switch self {
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT: return true
        case .claudeHaiku, .gpt41MiniAPI, .customEndpoint, .cursorAgent: return false
        }
    }
}

/// How finely the reply is cut before each piece is spoken: time to first audio against prosody.
/// PocketTTS's `normalizeText` turns every piece into a sentence, so `.token` and `.word` sound wrong on it by design.
public enum SpeechGranularity: String, Sendable, Equatable, Codable, CaseIterable {
    /// Every delta as it arrives.
    case token
    case word
    /// Whole sentences only; waits for the first terminator.
    case sentence
    /// System voice: a short first cut then sentences. PocketTTS: sentences only.
    case adaptive

    public var displayName: String {
        switch self {
        case .token: return "Token (as it streams)"
        case .word: return "Word by word"
        case .sentence: return "Sentence by sentence"
        case .adaptive: return "Automatic (recommended)"
        }
    }

    public var consequence: String {
        switch self {
        case .token:
            return "Audio starts as early as possible. On PocketTTS every fragment is "
                + "spoken as a finished sentence, so the rhythm will sound broken."
        case .word:
            return "One word at a time. On PocketTTS each word gets its own falling "
                + "intonation — useful for hearing the effect, not for real use."
        case .sentence:
            return "Waits for a full sentence before speaking. Most natural, and the "
                + "slowest to start."
        case .adaptive:
            return "Bicycle picks per engine: an early partial cut on the system voice, "
                + "whole sentences on PocketTTS."
        }
    }
}

/// How much audio the streaming recogniser decodes at a time: accuracy against latency. Each case is a ~430 MB download.
public enum StreamingChunkSizeChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// 160 ms. The default.
    case ms160
    /// 320 ms, about a third fewer errors.
    case ms320
    /// 1280 ms. The only chunk equal to the end-of-utterance debounce.
    case ms1280

    public var displayName: String {
        switch self {
        case .ms160: return "160 ms (lowest latency)"
        case .ms320: return "320 ms (more accurate)"
        case .ms1280: return "1280 ms (highest throughput)"
        }
    }

    public var consequence: String {
        switch self {
        case .ms160:
            return "Words appear fastest. FluidAudio measures around 8-9% word error."
        case .ms320:
            return "Words appear 160 ms later, with around 5.73% word error — a third fewer "
                + "mistakes. Needs its own download the first time."
        case .ms1280:
            return "Words appear over a second later, in larger pieces. Needs its own download "
                + "the first time."
        }
    }
}

/// Which compute units the speaking engine asks CoreML for. Default `.neuralEngine`: the GPU is contended.
/// The Mimi vocoder stays on CPU: its fp16 feedback loop turns ANE rounding into an audible beep.
public enum TTSPlacementChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// FluidAudio's default. Fastest per call on an idle Mac.
    case gpu
    /// Rank-4 ANE variants, FlowLM on the Neural Engine.
    case neuralEngine
    /// Key/value state resident on the ANE. Needs macOS 15; throws on older systems.
    case neuralEngineResident

    public var displayName: String {
        switch self {
        case .gpu: return "GPU (default)"
        case .neuralEngine: return "Neural Engine"
        case .neuralEngineResident: return "Neural Engine, resident state"
        }
    }

    public var consequence: String {
        switch self {
        case .gpu:
            return "Fastest when the machine is idle. Speech can stutter while builds are running, "
                + "because they compete for the same GPU."
        case .neuralEngine:
            return "Slightly slower per call, but nothing else on the machine competes for the "
                + "Neural Engine. Try this if speech breaks up while you build."
        case .neuralEngineResident:
            return "As above, with fewer dispatches per frame. Needs macOS 15 or newer, and falls "
                + "back to the GPU if it cannot load."
        }
    }
}

/// Whether the streaming recogniser names the Neural Engine or leaves it to CoreML (`.all`, which means GPU here).
public enum ASRPlacementChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// CoreML places the work (FluidAudio's default for this manager). Planned a 203 MB encoder for Metal each launch.
    case scheduler
    /// CPU and Neural Engine, with FluidAudio's residency hints.
    case neuralEngine

    public var displayName: String {
        switch self {
        case .scheduler: return "Automatic (default)"
        case .neuralEngine: return "Neural Engine"
        }
    }

    public var consequence: String {
        switch self {
        case .scheduler:
            return "CoreML picks, which on this hardware means the GPU."
        case .neuralEngine:
            return "Keeps recognition off the GPU, so builds and browsing do not slow it down."
        }
    }
}

public struct VoiceTuningSettings: Sendable, Equatable, Codable {
    public let firstChunkCharacters: Int
    public let asrModel: ASRModelChoice

    /// Only read when `asrModel` is `.eou`.
    public let streamingChunkSize: StreamingChunkSizeChoice

    /// Only read when `asrModel` is `.nemotron`.
    public let nemotronChunkSize: NemotronChunkSizeChoice

    /// Only read when `asrModel` is `.nemotron`.
    public let nemotronLanguage: NemotronLanguageChoice

    public let ttsPlacement: TTSPlacementChoice
    public let asrPlacement: ASRPlacementChoice
    public let ttsEngine: TTSEngineChoice

    /// A filename from the model pack; an unknown voice resolves to the default on load.
    public let ttsVoice: String

    public let modelChoice: VoiceModelChoice

    /// `.adaptive` is the default behaviour.
    public let speechGranularity: SpeechGranularity

    public let smartTurnEnabled: Bool

    /// A plain path, not a bookmark: read at conversation start, not across a sandbox boundary.
    public let smartTurnModelPath: String?

    /// Live pipeline telemetry in the panel, plus local JSONL logs under `~/.canvas-mac/logs` (kept 7 days, never uploaded).
    public let debugMode: Bool

    public let noSpeechTimeoutSeconds: Int

    /// The floor under `.agentDecides` is not a setting; see `DispatchPolicy`.
    public let dispatchPolicy: DispatchPolicy

    public let echoCanceller: EchoCancellerChoice
    /// See `BackgroundPermissionMode` for the default.
    public let backgroundPermissionMode: BackgroundPermissionMode

    /// Whether a lookup answer becomes an island or is only spoken. On by default: nothing to download.
    public let authoringEnabled: Bool

    /// Merge and implement checks are switchable separately. On by default.
    public let explainBeforeMerge: Bool
    public let explainBeforeImplement: Bool

    /// Free text, not an enum, so a new model needs no code change.
    public let authoringModel: String

    /// The base URL is stored as typed. The API key must never be here: it lives in the Keychain.
    public let authoringRoute: AuthoringRoute
    public let authoringEndpointBaseURL: String

    /// The spoken turn's model id on the custom endpoint. Free text.
    public let voiceEndpointModel: String

    /// Model id for a hosted voice route; empty means the route's pin. Cleared when the route changes.
    public let voiceModelOverride: String

    /// The spoken turn's own host. Empty means the authoring host.
    public let voiceEndpointBaseURL: String

    /// Sent only on the custom route. Voice defaults to `low` for latency; the card lane to `medium`.
    public let voiceEndpointEffort: EndpointReasoningEffort
    public let authoringEndpointEffort: EndpointReasoningEffort

    /// Per lane. `.fast` by default is safe: a lane whose fast mode is unusable falls through to the hosted route.
    public let voiceSpeed: SpeedMode
    public let authoringSpeed: SpeedMode
    /// Saved custom host and model are kept, but the live turn uses Bicycle while this is on.
    public let voiceUsesBicycleDefault: Bool
    /// Comma-separated model ids marked as seeing images; a pasted image is downscaled and sent to them.
    public let voiceImageModels: String
    public let authoringUsesBicycleDefault: Bool

    public var usesBicycleVoice: Bool {
        modelChoice == .customEndpoint ? voiceUsesBicycleDefault : voiceSpeed == .fast
    }

    public var usesBicycleAuthoring: Bool {
        authoringRoute == .customEndpoint ? authoringUsesBicycleDefault : authoringSpeed == .fast
    }

    /// Free text: both ride the CLI the user is logged into. Pre-fill the dispatch dialog.
    public let lookupModel: String
    public let codexLookupModel: String
    public let opencodeLookupModel: String
    public let piLookupModel: String
    public let cursorLookupModel: String

    /// `.modelDefault` and `.inherit` send no flag.
    public let lookupEffort: ReasoningEffort
    public let codexLookupEffort: ReasoningEffort
    public let opencodeLookupEffort: ReasoningEffort
    public let piLookupEffort: ReasoningEffort
    public let codexSandbox: CodexSandboxMode
    public let backgroundModelRoutingMode: BackgroundModelRoutingMode

    // Working memory is always on; a stored `workingMemoryEnabled` is ignored.

    /// A string because routes spell effort differently; the request builder maps it. Empty means "medium".
    public let workingMemoryEffort: String

    /// `nil` means the authoring route's model.
    public let workingMemoryModel: String?

    public static let defaultWorkingMemoryEffort = "medium"

    /// Trimmed; blank is the default; "xhigh" becomes "high" because no route has been sent it.
    static func workingMemoryEffortAccepted(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return defaultWorkingMemoryEffort }
        return trimmed == "xhigh" ? "high" : trimmed
    }

    /// Effort for every knowledge-base agent run. Empty means the model's default and no flag.
    public let knowledgeBaseEffort: String

    public static let defaultKnowledgeBaseEffort = "low"

    /// Used by a fresh install, an emptied box and the dialog.
    public static let defaultAuthoringModel = ModelCatalog.Role.authoringClaude

    public static let defaultChatGPTAuthoringModel = ModelCatalog.Role.authoringChatGPT

    /// Dispatch opens on Opus while cards stay on Sonnet.
    public static let defaultLookupModel = ModelCatalog.Role.dispatchClaude

    public static let defaultCodexLookupModel = ModelCatalog.Role.dispatchCodex

    public static let defaultCursorLookupModel = "composer-2.5"

    private enum CodingKeys: String, CodingKey {
        case firstChunkCharacters
        case asrModel
        case streamingChunkSize
        case nemotronChunkSize
        case nemotronLanguage
        case ttsPlacement
        case asrPlacement
        case ttsEngine
        case ttsVoice
        case modelChoice
        case speechGranularity
        case smartTurnEnabled
        case smartTurnModelPath
        case debugMode
        case noSpeechTimeoutSeconds
        case dispatchPolicy
        case echoCanceller
        case backgroundPermissionMode
        case authoringEnabled
        case explainBeforeMerge
        case explainBeforeImplement
        case authoringModel
        case authoringRoute
        case authoringEndpointBaseURL
        case voiceEndpointModel
        case voiceModelOverride
        case voiceSpeed
        case authoringSpeed
        case voiceUsesBicycleDefault = "voiceUsesSaralDefault"
        case voiceImageModels
        case authoringUsesBicycleDefault = "authoringUsesSaralDefault"
        case voiceEndpointBaseURL
        case voiceEndpointEffort
        case authoringEndpointEffort
        case lookupModel
        case codexLookupModel
        case opencodeLookupModel
        case piLookupModel
        case cursorLookupModel
        case lookupEffort
        case codexLookupEffort
        case opencodeLookupEffort
        case piLookupEffort
        case codexSandbox
        case backgroundModelRoutingMode
        case workingMemoryEffort
        case workingMemoryModel
        case knowledgeBaseEffort
    }

    /// Below 20 the first chunk stutters; above 160 it swallows most replies whole.
    public static let allowedFirstChunk = 20...160
    public static let allowedNoSpeechTimeout = 15...300
    /// Counted only while neither the person nor Bicycle speaks.
    public static let defaultNoSpeechTimeoutSeconds = 60

    /// The only entry point that sets `firstChunkCharacters`; it clamps, and `init(from:)` routes through it.
    public init(
        firstChunkCharacters: Int,
        asrModel: ASRModelChoice = .parakeet,
        streamingChunkSize: StreamingChunkSizeChoice = .ms160,
        nemotronChunkSize: NemotronChunkSizeChoice = .ms2240,
        nemotronLanguage: NemotronLanguageChoice = .automatic,
        ttsPlacement: TTSPlacementChoice = .neuralEngine,
        asrPlacement: ASRPlacementChoice = .neuralEngine,
        ttsEngine: TTSEngineChoice = .system,
        ttsVoice: String = PocketTTSVoice.defaultID,
        modelChoice: VoiceModelChoice = .claudeHaiku,
        speechGranularity: SpeechGranularity = .adaptive,
        smartTurnEnabled: Bool = false,
        smartTurnModelPath: String? = nil,
        debugMode: Bool = false,
        noSpeechTimeoutSeconds: Int = VoiceTuningSettings.defaultNoSpeechTimeoutSeconds,
        dispatchPolicy: DispatchPolicy = .confirmWrites,
        echoCanceller: EchoCancellerChoice = .apple,
        backgroundPermissionMode: BackgroundPermissionMode = .auto,
        authoringEnabled: Bool = true,
        explainBeforeMerge: Bool = true,
        explainBeforeImplement: Bool = true,
        authoringRoute: AuthoringRoute = .claudeAccount,
        // Empty, not a literal: the route decides what an unset model means.
        authoringModel: String = "",
        authoringEndpointBaseURL: String = "",
        voiceEndpointModel: String = "",
        voiceModelOverride: String = "",
        voiceSpeed: SpeedMode = .fast,
        authoringSpeed: SpeedMode = .fast,
        voiceUsesBicycleDefault: Bool = false,
        voiceImageModels: String = "",
        authoringUsesBicycleDefault: Bool = false,
        voiceEndpointBaseURL: String = "",
        voiceEndpointEffort: EndpointReasoningEffort = .low,
        authoringEndpointEffort: EndpointReasoningEffort = .medium,
        lookupModel: String = VoiceTuningSettings.defaultLookupModel,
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
        workingMemoryEffort: String = VoiceTuningSettings.defaultWorkingMemoryEffort,
        workingMemoryModel: String? = nil,
        knowledgeBaseEffort: String = VoiceTuningSettings.defaultKnowledgeBaseEffort
    ) {
        self.firstChunkCharacters = Self.allowedFirstChunk.clampedToBounds(firstChunkCharacters)
        self.asrModel = asrModel
        self.streamingChunkSize = streamingChunkSize
        self.nemotronChunkSize = nemotronChunkSize
        self.nemotronLanguage = nemotronLanguage
        self.ttsPlacement = ttsPlacement
        self.asrPlacement = asrPlacement
        self.ttsEngine = ttsEngine
        self.ttsVoice = ttsEngine == .bicycle ? BicycleCloudVoice.resolve(ttsVoice) : PocketTTSVoice.resolve(ttsVoice)
        self.modelChoice = modelChoice
        self.speechGranularity = speechGranularity
        self.smartTurnEnabled = smartTurnEnabled
        let trimmed = smartTurnModelPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.smartTurnModelPath = (trimmed?.isEmpty ?? true) ? nil : trimmed
        self.debugMode = debugMode
        self.noSpeechTimeoutSeconds = Self.allowedNoSpeechTimeout
            .clampedToBounds(noSpeechTimeoutSeconds)
        self.dispatchPolicy = dispatchPolicy
        self.echoCanceller = echoCanceller
        self.backgroundPermissionMode = backgroundPermissionMode
        self.authoringEnabled = authoringEnabled
        self.explainBeforeMerge = explainBeforeMerge
        self.explainBeforeImplement = explainBeforeImplement
        // Text boxes are trimmed; empty means the default, never an empty model id.
        self.authoringRoute = authoringRoute
        self.authoringEndpointBaseURL = authoringEndpointBaseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.voiceEndpointModel = voiceEndpointModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.voiceModelOverride = voiceModelOverride
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.voiceEndpointBaseURL = voiceEndpointBaseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.voiceEndpointEffort = voiceEndpointEffort
        self.authoringEndpointEffort = authoringEndpointEffort
        self.voiceSpeed = voiceSpeed
        self.authoringSpeed = authoringSpeed
        self.voiceUsesBicycleDefault = voiceUsesBicycleDefault
        self.voiceImageModels = voiceImageModels
        self.authoringUsesBicycleDefault = authoringUsesBicycleDefault
        // The custom route has no default model; `isAuthoringConfigured` reports it empty.
        let trimmedModel = authoringModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authoringModel = trimmedModel.isEmpty
            ? (authoringRoute.defaultModel ?? "")
            : trimmedModel
        let trimmedLookup = lookupModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lookupModel = trimmedLookup.isEmpty ? Self.defaultLookupModel : trimmedLookup
        let trimmedCodex = codexLookupModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.codexLookupModel = trimmedCodex.isEmpty ? Self.defaultCodexLookupModel : trimmedCodex
        let trimmedOpenCode = opencodeLookupModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.opencodeLookupModel = trimmedOpenCode.isEmpty ? "default" : trimmedOpenCode
        let trimmedPi = piLookupModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.piLookupModel = trimmedPi.isEmpty ? "default" : trimmedPi
        let trimmedCursor = cursorLookupModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cursorLookupModel = trimmedCursor.isEmpty ? Self.defaultCursorLookupModel : trimmedCursor
        self.lookupEffort = lookupEffort
        self.codexLookupEffort = codexLookupEffort
        self.opencodeLookupEffort = opencodeLookupEffort
        self.piLookupEffort = piLookupEffort
        self.codexSandbox = codexSandbox
        self.backgroundModelRoutingMode = backgroundModelRoutingMode
        self.workingMemoryEffort = Self.workingMemoryEffortAccepted(workingMemoryEffort)
        let trimmedMemoryModel = workingMemoryModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.workingMemoryModel = (trimmedMemoryModel?.isEmpty ?? true) ? nil : trimmedMemoryModel
        // Blank is a choice here ("Model default"), so it is kept.
        self.knowledgeBaseEffort = knowledgeBaseEffort.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Hosted routes are always configured; the custom route needs a model id. The Keychain key is not checked.
    public var isAuthoringConfigured: Bool {
        switch authoringRoute {
        case .claudeAccount, .chatGPTAccount:
            return !authoringModel.isEmpty
        case .customEndpoint:
            return !authoringModel.isEmpty && !authoringEndpointBaseURL.isEmpty
        }
    }

    /// The model id the spoken turn sends. The custom route reads `voiceEndpointModel`; the override applies to hosted routes only.
    public var voiceModelID: String {
        if modelChoice == .customEndpoint { return voiceEndpointModel }
        if modelChoice == .cursorAgent {
            return voiceModelOverride.isEmpty ? cursorLookupModel : voiceModelOverride
        }
        return voiceModelOverride.isEmpty ? modelChoice.modelID : voiceModelOverride
    }

    public var isVoiceEndpointConfigured: Bool {
        modelChoice != .customEndpoint
            || (!voiceEndpointModel.isEmpty && !resolvedVoiceEndpointBaseURL.isEmpty)
    }

    /// Falls back to the authoring host when the voice field is empty.
    public var resolvedVoiceEndpointBaseURL: String {
        voiceEndpointBaseURL.isEmpty ? authoringEndpointBaseURL : voiceEndpointBaseURL
    }

    public var voiceSharesAuthoringEndpoint: Bool {
        voiceEndpointBaseURL.isEmpty || voiceEndpointBaseURL == authoringEndpointBaseURL
    }

    /// `nil` means use the silence clock.
    public var smartTurnModelURL: URL? {
        guard smartTurnEnabled, let smartTurnModelPath else { return nil }
        return URL(fileURLWithPath: smartTurnModelPath)
    }

    /// An unknown raw value decodes as the default, so one stale field does not reset the whole file.
    private static func decodeEnumIfPresent<T: RawRepresentable & Decodable>(
        _ type: T.Type,
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        default fallback: T
    ) -> T where T.RawValue == String {
        guard let raw = try? container.decodeIfPresent(String.self, forKey: key) else {
            return fallback
        }
        guard let value = T(rawValue: raw) else {
            VoiceTuningSettings.traceUnknown(field: key.stringValue, raw: raw, using: fallback)
            return fallback
        }
        return value
    }

    private static func traceUnknown<T>(field: String, raw: String, using fallback: T) {
        guard ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" else { return }
        FileHandle.standardError.write(Data(
            "[canvas] settings: unknown \(field) \"\(raw)\" — using default \(fallback)\n".utf8))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(Int.self, forKey: .firstChunkCharacters)
        let model = Self.decodeEnumIfPresent(
            ASRModelChoice.self, from: container, forKey: .asrModel, default: .parakeet)
        // Every field after the first is `decodeIfPresent`: files on disk predate it, and absent means today's default.
        let chunkSize = Self.decodeEnumIfPresent(
            StreamingChunkSizeChoice.self, from: container, forKey: .streamingChunkSize,
            default: .ms160)
        let nemotronChunkSize = Self.decodeEnumIfPresent(
            NemotronChunkSizeChoice.self, from: container, forKey: .nemotronChunkSize,
            default: .ms2240)
        let nemotronLanguage = Self.decodeEnumIfPresent(
            NemotronLanguageChoice.self, from: container, forKey: .nemotronLanguage,
            default: .automatic)
        let ttsPlacement = Self.decodeEnumIfPresent(
            TTSPlacementChoice.self, from: container, forKey: .ttsPlacement, default: .neuralEngine)
        let asrPlacement = Self.decodeEnumIfPresent(
            ASRPlacementChoice.self, from: container, forKey: .asrPlacement, default: .neuralEngine)
        let engine = Self.decodeEnumIfPresent(
            TTSEngineChoice.self, from: container, forKey: .ttsEngine, default: .system)
        let ttsVoice = try container.decodeIfPresent(
            String.self, forKey: .ttsVoice) ?? PocketTTSVoice.defaultID
        let modelChoice = Self.decodeEnumIfPresent(
            VoiceModelChoice.self, from: container, forKey: .modelChoice, default: .claudeHaiku)
        let granularity = Self.decodeEnumIfPresent(
            SpeechGranularity.self, from: container, forKey: .speechGranularity, default: .adaptive)
        let smartTurn = try container.decodeIfPresent(Bool.self, forKey: .smartTurnEnabled) ?? false
        let smartTurnPath = try container.decodeIfPresent(String.self, forKey: .smartTurnModelPath)
        let debugMode = try container.decodeIfPresent(Bool.self, forKey: .debugMode) ?? false
        let noSpeechTimeout = try container.decodeIfPresent(
            Int.self, forKey: .noSpeechTimeoutSeconds) ?? Self.defaultNoSpeechTimeoutSeconds
        let canceller = Self.decodeEnumIfPresent(
            EchoCancellerChoice.self, from: container, forKey: .echoCanceller, default: .apple)
        let policy = Self.decodeEnumIfPresent(
            DispatchPolicy.self, from: container, forKey: .dispatchPolicy, default: .confirmWrites)
        let permissionMode = Self.decodeEnumIfPresent(
            BackgroundPermissionMode.self, from: container, forKey: .backgroundPermissionMode,
            default: .auto)
        let authoring = try container.decodeIfPresent(Bool.self, forKey: .authoringEnabled) ?? true
        let explainMerge = try container.decodeIfPresent(Bool.self, forKey: .explainBeforeMerge) ?? true
        let explainImplement = try container.decodeIfPresent(Bool.self, forKey: .explainBeforeImplement) ?? true
        let authoringModel = try container.decodeIfPresent(
            String.self, forKey: .authoringModel) ?? Self.defaultAuthoringModel
        // A file with no route loads as the Claude route with its model.
        let authoringRoute = Self.decodeEnumIfPresent(
            AuthoringRoute.self, from: container, forKey: .authoringRoute, default: .claudeAccount)
        let authoringEndpointBaseURL = try container.decodeIfPresent(
            String.self, forKey: .authoringEndpointBaseURL) ?? ""
        let voiceEndpointModel = try container.decodeIfPresent(
            String.self, forKey: .voiceEndpointModel) ?? ""
        let voiceModelOverride = try container.decodeIfPresent(
            String.self, forKey: .voiceModelOverride) ?? ""
        let voiceSpeed = Self.decodeEnumIfPresent(
            SpeedMode.self, from: container, forKey: .voiceSpeed, default: .fast)
        let authoringSpeed = Self.decodeEnumIfPresent(
            SpeedMode.self, from: container, forKey: .authoringSpeed, default: .fast)
        let voiceUsesBicycleDefault = try container.decodeIfPresent(
            Bool.self, forKey: .voiceUsesBicycleDefault) ?? false
        let voiceImageModels = try container.decodeIfPresent(
            String.self, forKey: .voiceImageModels) ?? ""
        let authoringUsesBicycleDefault = try container.decodeIfPresent(
            Bool.self, forKey: .authoringUsesBicycleDefault) ?? false
        let voiceEndpointBaseURL = try container.decodeIfPresent(
            String.self, forKey: .voiceEndpointBaseURL) ?? ""
        let voiceEndpointEffort = Self.decodeEnumIfPresent(
            EndpointReasoningEffort.self, from: container,
            forKey: .voiceEndpointEffort, default: .low)
        let authoringEndpointEffort = Self.decodeEnumIfPresent(
            EndpointReasoningEffort.self, from: container,
            forKey: .authoringEndpointEffort, default: .medium)
        let lookupModel = try container.decodeIfPresent(
            String.self, forKey: .lookupModel) ?? Self.defaultLookupModel
        let codexLookupModel = try container.decodeIfPresent(
            String.self, forKey: .codexLookupModel) ?? Self.defaultCodexLookupModel
        let opencodeLookupModel = try container.decodeIfPresent(
            String.self, forKey: .opencodeLookupModel) ?? "default"
        let piLookupModel = try container.decodeIfPresent(
            String.self, forKey: .piLookupModel) ?? "default"
        let cursorLookupModel = try container.decodeIfPresent(
            String.self, forKey: .cursorLookupModel) ?? Self.defaultCursorLookupModel
        let lookupEffort = Self.decodeEnumIfPresent(
            ReasoningEffort.self, from: container, forKey: .lookupEffort, default: .modelDefault)
        let codexLookupEffort = Self.decodeEnumIfPresent(
            ReasoningEffort.self, from: container, forKey: .codexLookupEffort, default: .modelDefault)
        let opencodeLookupEffort = Self.decodeEnumIfPresent(
            ReasoningEffort.self, from: container, forKey: .opencodeLookupEffort, default: .modelDefault)
        let piLookupEffort = Self.decodeEnumIfPresent(
            ReasoningEffort.self, from: container, forKey: .piLookupEffort, default: .modelDefault)
        let codexSandbox = Self.decodeEnumIfPresent(
            CodexSandboxMode.self, from: container, forKey: .codexSandbox, default: .inherit)
        let backgroundModelRoutingMode = Self.decodeEnumIfPresent(
            BackgroundModelRoutingMode.self, from: container,
            forKey: .backgroundModelRoutingMode, default: .manual)
        let workingMemoryEffort = try container.decodeIfPresent(
            String.self, forKey: .workingMemoryEffort) ?? Self.defaultWorkingMemoryEffort
        let workingMemoryModel = try container.decodeIfPresent(String.self, forKey: .workingMemoryModel)
        let knowledgeBaseEffort = try container.decodeIfPresent(
            String.self, forKey: .knowledgeBaseEffort) ?? Self.defaultKnowledgeBaseEffort
        self.init(
            firstChunkCharacters: raw,
            asrModel: model,
            streamingChunkSize: chunkSize,
            nemotronChunkSize: nemotronChunkSize,
            nemotronLanguage: nemotronLanguage,
            ttsPlacement: ttsPlacement,
            asrPlacement: asrPlacement,
            ttsEngine: engine,
            ttsVoice: ttsVoice,
            modelChoice: modelChoice,
            speechGranularity: granularity,
            smartTurnEnabled: smartTurn,
            smartTurnModelPath: smartTurnPath,
            debugMode: debugMode,
            noSpeechTimeoutSeconds: noSpeechTimeout,
            dispatchPolicy: policy,
            echoCanceller: canceller,
            backgroundPermissionMode: permissionMode,
            authoringEnabled: authoring,
            explainBeforeMerge: explainMerge,
            explainBeforeImplement: explainImplement,
            authoringRoute: authoringRoute,
            authoringModel: authoringModel,
            authoringEndpointBaseURL: authoringEndpointBaseURL,
            voiceEndpointModel: voiceEndpointModel,
            voiceModelOverride: voiceModelOverride,
            voiceSpeed: voiceSpeed,
            authoringSpeed: authoringSpeed,
            voiceUsesBicycleDefault: voiceUsesBicycleDefault,
            voiceImageModels: voiceImageModels,
            authoringUsesBicycleDefault: authoringUsesBicycleDefault,
            voiceEndpointBaseURL: voiceEndpointBaseURL,
            voiceEndpointEffort: voiceEndpointEffort,
            authoringEndpointEffort: authoringEndpointEffort,
            lookupModel: lookupModel,
            codexLookupModel: codexLookupModel,
            opencodeLookupModel: opencodeLookupModel,
            piLookupModel: piLookupModel,
            cursorLookupModel: cursorLookupModel,
            lookupEffort: lookupEffort,
            codexLookupEffort: codexLookupEffort,
            opencodeLookupEffort: opencodeLookupEffort,
            piLookupEffort: piLookupEffort,
            codexSandbox: codexSandbox,
            backgroundModelRoutingMode: backgroundModelRoutingMode,
            workingMemoryEffort: workingMemoryEffort,
            workingMemoryModel: workingMemoryModel,
            knowledgeBaseEffort: knowledgeBaseEffort
        )
    }
}

extension ClosedRange where Bound == Int {
    fileprivate func clampedToBounds(_ value: Int) -> Int {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}
