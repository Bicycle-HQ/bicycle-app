import Foundation
import Base
import RuntimeCore

// Each classifier uses a model the person already configured: per-turn ones on the voice lane,
// merge/implement ones on the authoring lane. Credential and model must come from one lane, or a
// model id goes to the wrong host.

/// The credential and model one classifier lane sends to.
public struct ClassifierRoute: Sendable, Equatable, CustomStringConvertible {

    /// Which configured model a classifier rides.
    public enum Lane: String, Sendable, Equatable, CaseIterable {
        case voice
        case authoring
    }

    /// The classifiers, each on the lane the ruling puts it on.
    public enum Classifier: String, Sendable, Equatable, CaseIterable {
        /// Did the person allow or deny a running agent's question?
        case permission
        /// Did the person say yes or no to a proposed brief?
        case confirmation
        /// Voice-model fallback when the System One turn router is unavailable.
        case turnRouter
        /// Is there a question worth asking before this merge?
        case comprehensionTrigger
        /// Did the spoken answer show understanding?
        case comprehensionGrader

        public var lane: Lane {
            switch self {
            case .permission, .confirmation, .turnRouter:
                return .voice
            case .comprehensionTrigger, .comprehensionGrader:
                return .authoring
            }
        }
    }

    public enum ResolveError: Error, Equatable, LocalizedError {
        /// Only custom routes can lack a model; hosted ones pin one.
        case noModel(Lane)
        /// Pairing it would send one account's model id to another account's host.
        case credentialDoesNotMatchRoute(Lane, route: String, credential: VoiceCredential.Kind)
        /// A custom credential with no host.
        case noBaseURL(Lane)

        public var errorDescription: String? {
            switch self {
            case let .noModel(lane):
                return "the \(lane.rawValue) lane has no model id configured"
            case let .credentialDoesNotMatchRoute(lane, route, credential):
                return "the \(lane.rawValue) lane is on \(route) but was handed a \(credential.rawValue) credential"
            case let .noBaseURL(lane):
                return "the \(lane.rawValue) lane's custom credential carries no host"
            }
        }
    }

    public let lane: Lane
    public let credential: VoiceCredential
    public let model: String

    /// Never renders the token: this value goes in trace lines.
    public var description: String {
        "lane=\(lane.rawValue) \(credential.description) model=\(model)"
    }

    // MARK: - Resolution

    /// Pairs the spoken turn's credential with `voiceModelID`.
    public static func voice(settings: VoiceTuningSettings, credential: VoiceCredential) throws -> ClassifierRoute {
        if credential.kind == .bicycleFastMode {
            return try make(lane: .voice, route: "saralFastMode", allowed: [.bicycleFastMode],
                            credential: credential, model: FastMode.modelID)
        }
        let allowed: [VoiceCredential.Kind]
        switch settings.modelChoice {
        case .claudeHaiku: allowed = [.claudeOAuth, .anthropicAPIKey]
        case .gpt41MiniAPI: allowed = [.openAIAPIKey]
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT: allowed = [.chatGPTSubscription]
        case .customEndpoint: allowed = [.customAPIKey]
        case .cursorAgent: allowed = [.cursorCLI]
        }
        return try make(lane: .voice, route: settings.modelChoice.rawValue, allowed: allowed,
                        credential: credential, model: settings.voiceModelID)
    }

    /// Pairs the card job's credential with `authoringModel`.
    public static func authoring(settings: VoiceTuningSettings, credential: VoiceCredential) throws -> ClassifierRoute {
        if credential.kind == .bicycleFastMode {
            return try make(lane: .authoring, route: "saralFastMode", allowed: [.bicycleFastMode],
                            credential: credential, model: FastMode.modelID)
        }
        let allowed: [VoiceCredential.Kind]
        switch settings.authoringRoute {
        case .claudeAccount: allowed = [.claudeOAuth, .anthropicAPIKey]
        case .chatGPTAccount: allowed = [.chatGPTSubscription]
        case .customEndpoint: allowed = [.customAPIKey]
        }
        return try make(lane: .authoring, route: settings.authoringRoute.rawValue, allowed: allowed,
                        credential: credential, model: settings.authoringModel)
    }

    private static func make(
        lane: Lane, route: String, allowed: [VoiceCredential.Kind],
        credential: VoiceCredential, model: String
    ) throws -> ClassifierRoute {
        guard allowed.contains(credential.kind) else {
            throw ResolveError.credentialDoesNotMatchRoute(lane, route: route, credential: credential.kind)
        }
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ResolveError.noModel(lane) }
        if (credential.kind == .customAPIKey || credential.kind == .bicycleFastMode),
           (credential.baseURL ?? "").isEmpty {
            throw ResolveError.noBaseURL(lane)
        }
        return ClassifierRoute(lane: lane, credential: credential, model: trimmed)
    }

    // MARK: - The request

    // URLRequest and `VoiceRequest.buildClassifier` are unavailable on WASI.
    #if !os(WASI)
    /// The request for one classifier call on this route.
    public func request(instructions: String, message: String,
                        maxTokens: Int? = nil, temperature: Double? = nil,
                        purpose: String? = nil) throws -> URLRequest {
        try VoiceRequest.buildClassifier(
            credential: credential, model: model, instructions: instructions, message: message,
            maxTokens: maxTokens, temperature: temperature, purpose: purpose)
    }
    #endif
}
