import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Decide

// — which model each classifier asks, and whether the request it builds can be sent.
struct ClassifierRouteTests {

    static let instructions = "Reply with one word."
    static let message = "Reply: I'm checking the current status of PR #22 now."

    static func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func messages(_ body: [String: Any]) throws -> [[String: Any]] {
        try #require(body["messages"] as? [[String: Any]])
    }

    // MARK: - Which lane each classifier is on

    @Test("the three inline classifiers ride the voice lane, the two merge-time ones the authoring lane")
    func lanesFollowTheRuling() {
        #expect(ClassifierRoute.Classifier.permission.lane == .voice)
        #expect(ClassifierRoute.Classifier.confirmation.lane == .voice)
        #expect(ClassifierRoute.Classifier.turnRouter.lane == .voice)
        #expect(ClassifierRoute.Classifier.comprehensionTrigger.lane == .authoring)
        #expect(ClassifierRoute.Classifier.comprehensionGrader.lane == .authoring)
        #expect(ClassifierRoute.Classifier.allCases.count == 5)
    }

    // MARK: - One test per credential kind

    @Test("a Claude OAuth token: the voice lane sends Haiku, the authoring lane the card model, both on the Messages wire")
    func claudeOAuth() throws {
        let credential = VoiceCredential(kind: .claudeOAuth, token: "sk-ant-oat-not-real")
        let settings = VoiceTuningSettings(firstChunkCharacters: 40,
            modelChoice: .claudeHaiku, authoringRoute: .claudeAccount, authoringModel: "claude-sonnet-5")

        let voice = try ClassifierRoute.voice(settings: settings, credential: credential)
        #expect(voice.lane == .voice)
        #expect(voice.model == "claude-haiku-4-5")
        #expect(voice.credential == credential)

        let authoring = try ClassifierRoute.authoring(settings: settings, credential: credential)
        #expect(authoring.lane == .authoring)
        #expect(authoring.model == "claude-sonnet-5")
        #expect(authoring.credential == credential)

        for route in [voice, authoring] {
            let request = try route.request(instructions: Self.instructions, message: Self.message)
            #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ant-oat-not-real")
            #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
            #expect(request.value(forHTTPHeaderField: "x-api-key") == nil)
            let body = try Self.body(request)
            #expect(body["model"] as? String == route.model)
            #expect(body["system"] as? String == Self.instructions)
            #expect(body["max_tokens"] as? Int == VoiceRequest.classifierMaxTokens)
            #expect(body["stream"] as? Bool == true)
            #expect(body["tools"] == nil, "a classifier offers no tools")
            let messages = try Self.messages(body)
            #expect(messages.count == 1)
            #expect(messages[0]["role"] as? String == "user")
            #expect(messages[0]["content"] as? String == Self.message)
        }
    }

    @Test("an Anthropic API key: the voice lane honours the hosted-model override, the authoring lane the card model")
    func anthropicAPIKey() throws {
        let credential = VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-api-not-real")
        let settings = VoiceTuningSettings(firstChunkCharacters: 40,
            modelChoice: .claudeHaiku, authoringRoute: .claudeAccount,
            authoringModel: "claude-sonnet-5", voiceModelOverride: "claude-sonnet-5-mini")

        let voice = try ClassifierRoute.voice(settings: settings, credential: credential)
        #expect(voice.model == "claude-sonnet-5-mini", "the override is what the voice turn sends, so it is what the classifier sends")

        let authoring = try ClassifierRoute.authoring(settings: settings, credential: credential)
        #expect(authoring.model == "claude-sonnet-5")

        for route in [voice, authoring] {
            let request = try route.request(instructions: Self.instructions, message: Self.message)
            #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
            #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-api-not-real")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try Self.body(request)
            #expect(body["model"] as? String == route.model)
            #expect(body["tools"] == nil)
        }
    }

    @Test("an OpenAI API key: the voice lane sends the route's model on the Responses wire; no authoring route spends it")
    func openAIAPIKey() throws {
        let credential = VoiceCredential(kind: .openAIAPIKey, token: "sk-proj-not-real")
        let settings = VoiceTuningSettings(firstChunkCharacters: 40,
            modelChoice: .gpt41MiniAPI, authoringRoute: .claudeAccount, authoringModel: "claude-sonnet-5")

        let voice = try ClassifierRoute.voice(settings: settings, credential: credential)
        #expect(voice.model == "gpt-4.1-mini")

        let request = try voice.request(instructions: Self.instructions, message: Self.message)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-proj-not-real")
        let body = try Self.body(request)
        #expect(body["model"] as? String == "gpt-4.1-mini")
        #expect(body["instructions"] as? String == Self.instructions)
        #expect(body["input"] as? String == Self.message)
        #expect(body["stream"] as? Bool == true)
        #expect(body["tools"] == nil)

        // The authoring routes are Claude, ChatGPT and custom.
        for route in AuthoringRoute.allCases {
            let mismatched = VoiceTuningSettings(firstChunkCharacters: 40,
                authoringRoute: route, authoringModel: "some-model",
                authoringEndpointBaseURL: "https://example.test")
            #expect(throws: ClassifierRoute.ResolveError.self) {
                try ClassifierRoute.authoring(settings: mismatched, credential: credential)
            }
        }
    }

    @Test("a ChatGPT subscription: both lanes send their configured model on the ChatGPT wire with no token of their own")
    func chatGPTSubscription() throws {
        let credential = VoiceCredential(kind: .chatGPTSubscription, token: "")
        let settings = VoiceTuningSettings(firstChunkCharacters: 40,
            modelChoice: .gpt56LunaChatGPT, authoringRoute: .chatGPTAccount, authoringModel: "gpt-5.6-luna")

        let voice = try ClassifierRoute.voice(settings: settings, credential: credential)
        #expect(voice.model == "gpt-5.6-luna")
        let authoring = try ClassifierRoute.authoring(settings: settings, credential: credential)
        #expect(authoring.model == "gpt-5.6-luna")

        for route in [voice, authoring] {
            let request = try route.request(instructions: Self.instructions, message: Self.message)
            #expect(request.url?.absoluteString == "https://chatgpt.com/backend-api/wham/responses")
            // The bearer is attached at send time by the app target; the request carries none, by design.
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try Self.body(request)
            #expect(body["model"] as? String == route.model)
            #expect(body["instructions"] as? String == Self.instructions)
            #expect(body["store"] as? Bool == false)
            #expect(body["stream"] as? Bool == true)
            #expect(body["tools"] == nil)
            let input = try #require(body["input"] as? [[String: Any]])
            #expect(input.count == 1)
            #expect(input[0]["role"] as? String == "user")
        }
    }

    /// The bug.
    @Test("a custom endpoint: both lanes build a chat-completions request, each at its own configured model")
    func customEndpoint() throws {
        let credential = VoiceCredential(
            kind: .customAPIKey, token: "sk-custom-not-real",
            baseURL: "https://api.inceptionlabs.ai", effort: .low)
        let settings = VoiceTuningSettings(firstChunkCharacters: 40,
            modelChoice: .customEndpoint,
            authoringRoute: .customEndpoint, authoringModel: "mercury-2.5-large",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
            voiceEndpointModel: "mercury-2.5")

        let voice = try ClassifierRoute.voice(settings: settings, credential: credential)
        #expect(voice.model == "mercury-2.5")
        let authoring = try ClassifierRoute.authoring(settings: settings, credential: credential)
        #expect(authoring.model == "mercury-2.5-large")

        for route in [voice, authoring] {
            let request = try route.request(instructions: Self.instructions, message: Self.message)
            #expect(request.url?.absoluteString == "https://api.inceptionlabs.ai/v1/chat/completions")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-custom-not-real")
            #expect(request.value(forHTTPHeaderField: "content-type") == "application/json")

            let body = try Self.body(request)
            #expect(body["model"] as? String == route.model)
            #expect(body["stream"] as? Bool == true)
            #expect(body["reasoning_effort"] as? String == "low")
            #expect(body["tools"] == nil, "a classifier offers no tools")
            #expect(body["tool_choice"] == nil)
            #expect(body["instructions"] == nil, "chat completions has no instructions field; the prompt is the first message")

            let messages = try Self.messages(body)
            #expect(messages.count == 2)
            #expect(messages[0]["role"] as? String == "system")
            #expect(messages[0]["content"] as? String == Self.instructions)
            #expect(messages[1]["role"] as? String == "user")
            #expect(messages[1]["content"] as? String == Self.message)
        }
    }

    /// On this wire the reasoning tokens come out of the same budget as the reply.
    @Test("the chat-completions ceiling leaves room for a reasoning model to think before it answers")
    func chatCompletionsCeilingLeavesRoomForReasoning() throws {
        let credential = VoiceCredential(
            kind: .customAPIKey, token: "k", baseURL: "https://api.inceptionlabs.ai")
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .customEndpoint,
                                           authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
                                           voiceEndpointModel: "mercury-2.5")
        let route = try ClassifierRoute.voice(settings: settings, credential: credential)
        let body = try Self.body(try route.request(instructions: "i", message: "m"))

        let ceiling = try #require(body["max_completion_tokens"] as? Int)
        #expect(ceiling == VoiceRequest.chatCompletionsVoiceMaxTokens)
        #expect(ceiling >= 3000, "Inception's floor for a medium-effort reply")
    }

    @Test("an endpoint-default effort sends no reasoning_effort field at all")
    func endpointDefaultEffortOmitsTheField() throws {
        let credential = VoiceCredential(
            kind: .customAPIKey, token: "k", baseURL: "https://api.inceptionlabs.ai",
            effort: .endpointDefault)
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .customEndpoint,
                                           authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
                                           voiceEndpointModel: "mercury-2.5")
        let route = try ClassifierRoute.voice(settings: settings, credential: credential)
        let body = try Self.body(try route.request(instructions: "i", message: "m"))
        #expect(body["reasoning_effort"] == nil)
    }

    // MARK: - The credential and the model come from the same place

    @Test("a credential from one route is never paired with another route's model")
    func aCredentialMustMatchTheRouteItsModelComesFrom() {
        let claude = VoiceCredential(kind: .claudeOAuth, token: "t")
        let custom = VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://h.test")

        // The owner's machine: voice on a custom endpoint. A Claude token must not be paired with `mercury-2.5`.
        let customVoice = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .customEndpoint,
                                              authoringEndpointBaseURL: "https://h.test",
                                              voiceEndpointModel: "mercury-2.5")
        #expect(throws: ClassifierRoute.ResolveError.self) {
            try ClassifierRoute.voice(settings: customVoice, credential: claude)
        }

        // And the reverse: a custom key must not be sent `claude-haiku-4-5`.
        let claudeVoice = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .claudeHaiku)
        #expect(throws: ClassifierRoute.ResolveError.self) {
            try ClassifierRoute.voice(settings: claudeVoice, credential: custom)
        }

        // The authoring lane applies the same rule.
        let claudeAuthoring = VoiceTuningSettings(firstChunkCharacters: 40, authoringRoute: .claudeAccount, authoringModel: "claude-sonnet-5")
        #expect(throws: ClassifierRoute.ResolveError.self) {
            try ClassifierRoute.authoring(settings: claudeAuthoring, credential: custom)
        }
    }

    @Test("a lane with no model id resolves to nothing rather than to an empty model")
    func anEmptyModelIsRefused() {
        let custom = VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://h.test")
        let noVoiceModel = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .customEndpoint,
                                               authoringEndpointBaseURL: "https://h.test",
                                               voiceEndpointModel: "")
        #expect(throws: ClassifierRoute.ResolveError.noModel(.voice)) {
            try ClassifierRoute.voice(settings: noVoiceModel, credential: custom)
        }
        let noAuthoringModel = VoiceTuningSettings(firstChunkCharacters: 40, authoringRoute: .customEndpoint, authoringModel: "",
                                                   authoringEndpointBaseURL: "https://h.test")
        #expect(throws: ClassifierRoute.ResolveError.noModel(.authoring)) {
            try ClassifierRoute.authoring(settings: noAuthoringModel, credential: custom)
        }
    }

    @Test("a custom credential with no host is refused before a request is built")
    func aCustomCredentialNeedsAHost() {
        let hostless = VoiceCredential(kind: .customAPIKey, token: "k")
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .customEndpoint,
                                           authoringEndpointBaseURL: "https://h.test",
                                           voiceEndpointModel: "mercury-2.5")
        #expect(throws: ClassifierRoute.ResolveError.noBaseURL(.voice)) {
            try ClassifierRoute.voice(settings: settings, credential: hostless)
        }
    }

    @Test("a route's description names the lane, the credential kind, the host and the model, never the token")
    func descriptionNeverRendersTheToken() throws {
        let credential = VoiceCredential(
            kind: .customAPIKey, token: "sk-secret-value", baseURL: "https://api.inceptionlabs.ai")
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .customEndpoint,
                                           authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
                                           voiceEndpointModel: "mercury-2.5")
        let route = try ClassifierRoute.voice(settings: settings, credential: credential)
        let text = route.description
        #expect(text.contains("voice"))
        #expect(text.contains("customAPIKey"))
        #expect(text.contains("api.inceptionlabs.ai"))
        #expect(text.contains("mercury-2.5"))
        #expect(!text.contains("sk-secret-value"))
    }
}
