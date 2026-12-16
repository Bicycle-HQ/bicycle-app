import Foundation
import Testing
@testable import Base

/// Changing a route rebuilds `VoiceTuningSettings` field by field, so a field left out of that call silently
/// resets to its default.
struct RouteChangeKeepsFieldsTests {

    private static func other<T: CaseIterable & Equatable>(_ value: T) -> T {
        T.allCases.first { $0 != value }!
    }

    /// Every field set away from its default.
    private static let everyFieldSet: VoiceTuningSettings = {
        let base = VoiceTuningSettings(firstChunkCharacters: 40)
        return VoiceTuningSettings(
            firstChunkCharacters: 90,
            asrModel: other(base.asrModel),
            streamingChunkSize: other(base.streamingChunkSize),
            nemotronChunkSize: other(base.nemotronChunkSize),
            nemotronLanguage: other(base.nemotronLanguage),
            ttsPlacement: other(base.ttsPlacement),
            asrPlacement: other(base.asrPlacement),
            ttsEngine: other(base.ttsEngine),
            ttsVoice: "vera",
            modelChoice: .gpt54MiniChatGPT,
            speechGranularity: other(base.speechGranularity),
            smartTurnEnabled: true,
            smartTurnModelPath: "/models/turn",
            debugMode: true,
            noSpeechTimeoutSeconds: 120,
            dispatchPolicy: other(base.dispatchPolicy),
            echoCanceller: other(base.echoCanceller),
            backgroundPermissionMode: other(base.backgroundPermissionMode),
            authoringEnabled: false,
            explainBeforeMerge: false,
            explainBeforeImplement: false,
            authoringRoute: .chatGPTAccount,
            authoringModel: "an-authoring-model",
            authoringEndpointBaseURL: "https://example.test/v1",
            voiceEndpointModel: "a-voice-endpoint-model",
            voiceModelOverride: "a-voice-override",
            voiceSpeed: other(base.voiceSpeed),
            authoringSpeed: other(base.authoringSpeed),
            voiceUsesBicycleDefault: true,
            voiceImageModels: "an-image-model",
            authoringUsesBicycleDefault: true,
            voiceEndpointBaseURL: "https://voice.example.test/v1",
            voiceEndpointEffort: other(base.voiceEndpointEffort),
            authoringEndpointEffort: other(base.authoringEndpointEffort),
            lookupModel: "a-lookup-model",
            codexLookupModel: "a-codex-lookup-model",
            opencodeLookupModel: "an-opencode-lookup-model",
            piLookupModel: "a-pi-lookup-model",
            cursorLookupModel: "a-cursor-lookup-model",
            lookupEffort: other(base.lookupEffort),
            codexLookupEffort: other(base.codexLookupEffort),
            opencodeLookupEffort: other(base.opencodeLookupEffort),
            piLookupEffort: other(base.piLookupEffort),
            codexSandbox: other(base.codexSandbox),
            backgroundModelRoutingMode: other(base.backgroundModelRoutingMode),
            workingMemoryEffort: "high",
            workingMemoryModel: "gpt-sol",
            knowledgeBaseEffort: "xhigh"
        )
    }()

    private static func json(_ settings: VoiceTuningSettings) throws -> [String: Any] {
        let data = try JSONEncoder().encode(settings)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return (a as? NSObject)?.isEqual(b) ?? false
    }

    @Test("the fixture sets every encoded field away from its default")
    func fixtureCoversEveryField() throws {
        let defaults = try Self.json(VoiceTuningSettings(firstChunkCharacters: 40))
        let set = try Self.json(Self.everyFieldSet)
        #expect(set.count >= defaults.count)
        for (key, value) in set {
            #expect(!Self.same(value, defaults[key]), "\(key) is at its default in the fixture")
        }
    }

    @Test("changing the authoring route keeps every field but the route and its model")
    func authoringRouteKeepsFields() throws {
        let before = try Self.json(Self.everyFieldSet)
        let after = try Self.json(Self.everyFieldSet.changingAuthoringRoute(to: .claudeAccount))
        let changed: Set<String> = ["authoringRoute", "authoringModel"]
        for (key, value) in before where !changed.contains(key) {
            #expect(Self.same(value, after[key]), "changingAuthoringRoute dropped \(key)")
        }
    }

    @Test("changing the voice route keeps every field but the route and its override")
    func voiceRouteKeepsFields() throws {
        let before = try Self.json(Self.everyFieldSet)
        let after = try Self.json(Self.everyFieldSet.changingVoiceRoute(to: .claudeHaiku))
        let changed: Set<String> = ["modelChoice", "voiceModelOverride"]
        for (key, value) in before where !changed.contains(key) {
            #expect(Self.same(value, after[key]), "changingVoiceRoute dropped \(key)")
        }
    }
}
