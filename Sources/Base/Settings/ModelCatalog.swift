import Foundation

/// One model a person can pick, labelled with its purpose. No latency figure: it depends on host and network.
public struct ModelOption: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    /// What choosing it buys and costs, in a few words.
    public let purpose: String

    public init(id: String, purpose: String) {
        self.id = id
        self.purpose = purpose
    }

    public var label: String { "\(id) — \(purpose)" }
}

/// The models Canvas knows by name. Hosted routes get a list; the custom endpoint gets a box.
public enum ModelCatalog {

    // MARK: - Model ids

    /// Every model id Canvas sends, written once. `ModelCatalogLintTests` fails if one is spelled elsewhere.
    public enum ID {
        public static let claudeHaiku45 = "claude-haiku-4-5"
        /// Accepted by Claude Code 2.1.314 (`claude -p`).
        public static let claudeHaiku55 = "claude-haiku-5-5"
        public static let claudeSonnet5 = "claude-sonnet-5"
        /// A bare "sonnet" means it.
        public static let claudeSonnet55 = "claude-sonnet-5-5"
        public static let claudeOpus5 = "claude-opus-5"
        /// The CLI's `opus` alias resolves to it.
        public static let claudeOpus55 = "claude-opus-5-5"
        public static let claudeFable51 = "claude-fable-5-1"
        public static let gpt41Mini = "gpt-4.1-mini"
        public static let gpt54Mini = "gpt-5.4-mini"
        public static let gpt55 = "gpt-5.5"
        public static let gpt56Luna = "gpt-5.6-luna"
        public static let gpt56Terra = "gpt-5.6-terra"
        /// Accepted by the ChatGPT account's backend.
        public static let gpt56Sol = "gpt-5.6-sol"
        public static let gpt56Astra = "gpt-6-astra"
        /// Listed in Codex 0.156.1's `~/.codex/models_cache.json`.
        public static let gpt6Sol = "gpt-6-sol"
        public static let gpt6Luna = "gpt-6-luna"
        public static let composer25 = "composer-2.5"
        public static let composer25Fast = "composer-2.5-fast"
    }

    public enum Role {
        public static let voiceClaude = ID.claudeHaiku55
        public static let voiceOpenAIAPI = ID.gpt41Mini
        public static let voiceChatGPTMini = ID.gpt54Mini
        public static let voiceChatGPTLuna = ID.gpt56Luna
        public static let voiceCursor = ID.composer25
        public static let authoringClaude = ID.claudeSonnet55
        public static let authoringChatGPT = ID.gpt56Terra
        /// Repairs an island and writes its follow-up questions.
        public static let islandRepairClaude = ID.claudeSonnet55
        public static let islandRepairChatGPT = ID.gpt56Terra
        public static let digestExtractor = ID.claudeHaiku55
        public static let conversationSummarizer = ID.claudeSonnet55
        public static let whyExtractor = ID.claudeHaiku55
        public static let boardNamer = ID.claudeHaiku55
        /// A fresh install's dispatch default (via `VoiceTuningSettings.defaultLookupModel`).
        public static let dispatchClaude = ID.claudeOpus55
        public static let dispatchCodex = ID.gpt6Sol
        public static let memoryManagerClaude = ID.claudeOpus55
        public static let memoryManagerCodex = ID.gpt6Sol
    }

    // MARK: - Dispatch models

    /// `spokenForms` feed the recogniser's keyterms and the voice prompt's transcription block.
    /// Route aliases live separately in `VoiceTranscriptionVocabulary`, gated so they do not fire on ordinary English.
    public struct DispatchModel: Sendable, Equatable {
        public let id: String
        /// The dispatch sheet's short name, and a keyterm.
        public let name: String
        /// Written forms first, spelled-out last.
        public let spokenForms: [String]

        public init(id: String, name: String, spokenForms: [String]) {
            self.id = id
            self.name = name
            self.spokenForms = spokenForms
        }
    }

    /// Newest first. Verified with `claude -p` on 2.1.314 (Fable 5.2 is not accepted there).
    public static let claudeDispatchModels: [DispatchModel] = [
        DispatchModel(id: ID.claudeOpus55, name: "Opus 5.5",
                      spokenForms: ["Claude Opus 5.5", "Opus five point five"]),
        DispatchModel(id: ID.claudeOpus5, name: "Opus 5",
                      spokenForms: ["Claude Opus 5", "Opus five"]),
        DispatchModel(id: ID.claudeSonnet55, name: "Sonnet 5.5",
                      spokenForms: ["Claude Sonnet 5.5", "Sonnet five point five"]),
        DispatchModel(id: ID.claudeSonnet5, name: "Sonnet 5",
                      spokenForms: ["Claude Sonnet 5", "Sonnet five"]),
        DispatchModel(id: ID.claudeFable51, name: "Fable 5.1",
                      spokenForms: ["Claude Fable 5.1", "Fable five point one"]),
        DispatchModel(id: ID.claudeHaiku55, name: "Haiku 5.5",
                      spokenForms: ["Claude Haiku 5.5", "Haiku five point five"]),
        DispatchModel(id: ID.claudeHaiku45, name: "Haiku 4.5",
                      spokenForms: ["Claude Haiku 4.5", "Haiku four point five"]),
    ]

    /// Codex 0.156.1's list (`~/.codex/models_cache.json`, visibility "list"), newest first.
    public static let codexDispatchModels: [DispatchModel] = [
        DispatchModel(id: ID.gpt56Astra, name: "GPT-6 Astra", spokenForms: ["GPT six Astra"]),
        DispatchModel(id: ID.gpt6Sol, name: "GPT-6 Sol", spokenForms: ["GPT six Sol"]),
        DispatchModel(id: ID.gpt6Luna, name: "GPT-6 Luna", spokenForms: ["GPT six Luna"]),
        DispatchModel(id: ID.gpt56Sol, name: "GPT-5.6 Sol", spokenForms: ["GPT five point six Sol"]),
        DispatchModel(id: ID.gpt56Terra, name: "GPT-5.6 Terra", spokenForms: ["GPT five point six Terra"]),
        DispatchModel(id: ID.gpt56Luna, name: "GPT-5.6 Luna", spokenForms: ["GPT five point six Luna"]),
        DispatchModel(id: ID.gpt55, name: "GPT-5.5", spokenForms: ["GPT five point five"]),
    ]

    public static let claudeDispatch: [(id: String, name: String)] = claudeDispatchModels.map { ($0.id, $0.name) }
    public static let codexDispatch: [(id: String, name: String)] = codexDispatchModels.map { ($0.id, $0.name) }

    // MARK: - Answering out loud

    /// Latency-sensitive, so fastest first.
    public static let claudeVoice: [ModelOption] = [
        ModelOption(id: ID.claudeHaiku55, purpose: "fastest, good enough to talk to"),
        ModelOption(id: ID.claudeSonnet55, purpose: "better answers, a beat slower"),
        ModelOption(id: ID.claudeOpus5, purpose: "the most careful, and the slowest to start"),
    ]

    public static let chatGPTVoice: [ModelOption] = [
        ModelOption(id: ID.gpt54Mini, purpose: "fastest, good enough to talk to"),
        ModelOption(id: ID.gpt56Luna, purpose: "quick, and never stops to reason"),
        ModelOption(id: ID.gpt56Terra, purpose: "better answers, a beat slower"),
    ]

    public static let openAIAPIVoice: [ModelOption] = [
        ModelOption(id: ID.gpt41Mini, purpose: "fastest, good enough to talk to"),
    ]

    public static let cursorVoice: [ModelOption] = [
        ModelOption(id: ID.composer25, purpose: "balanced, good for talking"),
        ModelOption(id: ID.composer25Fast, purpose: "faster replies"),
    ]

    // MARK: - Writing the card

    /// A card is read, not heard, so the middle option is the default.
    public static let claudeCards: [ModelOption] = [
        ModelOption(id: ID.claudeHaiku55, purpose: "quickest card, thinner explanation"),
        ModelOption(id: ID.claudeSonnet55, purpose: "the default: a good card, quickly"),
        ModelOption(id: ID.claudeOpus5, purpose: "the best explanation, and the longest wait"),
    ]

    public static let chatGPTCards: [ModelOption] = [
        ModelOption(id: ID.gpt54Mini, purpose: "quickest card, thinner explanation"),
        ModelOption(id: ID.gpt56Terra, purpose: "the default: a good card, quickly"),
    ]

    // MARK: - Dispatched work

    /// Background work: described by how much repository the model holds, not speed.
    public static let claudeLookup: [ModelOption] = [
        ModelOption(id: ID.claudeOpus55, purpose: "the default: the newest, for the whole picture"),
        ModelOption(id: ID.claudeOpus5, purpose: "the previous Opus, for the whole picture"),
        ModelOption(id: ID.claudeSonnet55, purpose: "the newest Sonnet, steady across several files"),
        ModelOption(id: ID.claudeSonnet5, purpose: "steady across several files"),
        ModelOption(id: ID.claudeFable51, purpose: "the Fable line"),
        ModelOption(id: ID.claudeHaiku45, purpose: "cheapest, for a question one file answers"),
    ]

    public static let codexLookup: [ModelOption] = [
        ModelOption(id: ID.gpt56Astra, purpose: "the most capable, and the slowest"),
        ModelOption(id: ID.gpt6Sol, purpose: "the default: the newest all-rounder"),
        ModelOption(id: ID.gpt6Luna, purpose: "the newest quick model"),
        ModelOption(id: ID.gpt56Sol, purpose: "the previous Sol, for the whole picture"),
        ModelOption(id: ID.gpt56Terra, purpose: "steady across several files"),
        ModelOption(id: ID.gpt56Luna, purpose: "quick, for a question one file answers"),
        ModelOption(id: ID.gpt55, purpose: "the oldest listed, low to extra high reasoning only"),
    ]
}
