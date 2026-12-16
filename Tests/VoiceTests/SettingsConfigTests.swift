import Foundation
import Testing
@testable import Base
@testable import Runtime

/// The six per-element configs. These types are storage-agnostic on purpose.
struct SettingsConfigTests {

    // MARK: - Every field has exactly one home

    /// The guard that makes "a field with nowhere to live" impossible.
    @Test("every setting belongs to exactly one config, and none to two")
    func everyFieldHasExactlyOneHome() {
        let claimed = ASRConfig.fieldNames
            + TTSConfig.fieldNames
            + VoiceLLMConfig.fieldNames
            + AuthoringLLMConfig.fieldNames
            + AgentConfig.fieldNames
            + AppConfig.fieldNames

        // The configs name stored keys.
        let storedKey = ["voiceUsesBicycleDefault": "voiceUsesSaralDefault",
                         "authoringUsesBicycleDefault": "authoringUsesSaralDefault"]
        let stored = Set(Mirror(reflecting: VoiceTuningSettings(firstChunkCharacters: 40))
            .children.compactMap(\.label).map { storedKey[$0] ?? $0 })

        let duplicates = claimed.filter { name in claimed.filter { $0 == name }.count > 1 }
        #expect(duplicates.isEmpty, "claimed by two configs: \(Set(duplicates).sorted())")

        let homeless = stored.subtracting(claimed).sorted()
        #expect(homeless.isEmpty, "settings with no config: \(homeless)")

        let orphaned = Set(claimed).subtracting(stored).sorted()
        #expect(orphaned.isEmpty, "configs claiming a field that no longer exists: \(orphaned)")
    }

    // MARK: - Round trips

    /// Every field set to something that is NOT its default.
    static let everything = VoiceTuningSettings(
        firstChunkCharacters: 55,
        asrModel: .eou,
        streamingChunkSize: .ms1280,
        nemotronChunkSize: .ms560,
        ttsPlacement: .gpu,
        asrPlacement: .scheduler,
        ttsEngine: .pocket,
        ttsVoice: "eponine",
        modelChoice: .customEndpoint,
        speechGranularity: .sentence,
        smartTurnEnabled: true,
        debugMode: true,
        dispatchPolicy: .confirmEverything,
        echoCanceller: .localvqeJoint,
        backgroundPermissionMode: .inherit,
        authoringEnabled: false,
        explainBeforeMerge: false,
        explainBeforeImplement: true,
        authoringRoute: .customEndpoint,
        authoringModel: "mercury-2.5",
        authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
        voiceEndpointModel: "gemma-4-26b-a4b-it",
        voiceModelOverride: "claude-opus-5",
        voiceEndpointBaseURL: "https://api.autoloops.ai/v1",
        voiceEndpointEffort: .instant,
        authoringEndpointEffort: .high,
        lookupModel: "claude-opus-5",
        codexLookupModel: "gpt-5.6-terra",
        lookupEffort: .high,
        codexSandbox: .readOnly,
        backgroundModelRoutingMode: .automatic,
        workingMemoryEffort: "high",
        workingMemoryModel: "claude-sonnet-5",
        knowledgeBaseEffort: "xhigh"
    )

    /// Each config survives the trip through the string dictionary the store keeps.
    @Test("every config round-trips through its string rows")
    func everyConfigRoundTrips() {
        let settings = Self.everything

        #expect(ASRConfig(settings).rows.isEmpty == false)
        #expect(ASRConfig(rows: ASRConfig(settings).rows) == ASRConfig(settings))
        #expect(TTSConfig(rows: TTSConfig(settings).rows) == TTSConfig(settings))
        #expect(VoiceLLMConfig(rows: VoiceLLMConfig(settings).rows) == VoiceLLMConfig(settings))
        #expect(AuthoringLLMConfig(rows: AuthoringLLMConfig(settings).rows)
            == AuthoringLLMConfig(settings))
        #expect(AgentConfig(rows: AgentConfig(settings).rows) == AgentConfig(settings))
        #expect(AppConfig(rows: AppConfig(settings).rows) == AppConfig(settings))
    }

    /// The whole object, apart and back together, unchanged.
    @Test("the whole settings object survives being split into six and reassembled")
    func wholeObjectSurvivesTheSplit() {
        let settings = Self.everything
        let rebuilt = VoiceTuningSettings(
            asr: ASRConfig(settings),
            tts: TTSConfig(settings),
            voiceLLM: VoiceLLMConfig(settings),
            authoringLLM: AuthoringLLMConfig(settings),
            agent: AgentConfig(settings),
            app: AppConfig(settings)
        )
        #expect(rebuilt == settings)
    }

    // MARK: - Missing and unreadable values

    /// Empty rows are a fresh install, and must give the same defaults a fresh install gets rather than zeroes.
    @Test("empty rows give the same defaults as a fresh install")
    func emptyRowsGiveFreshDefaults() {
        // (f250bd47): a fresh install's first chunk is 80.
        let fresh = VoiceTuningSettings(firstChunkCharacters: 80)
        let fromNothing = VoiceTuningSettings(
            asr: ASRConfig(rows: [:]), tts: TTSConfig(rows: [:]),
            voiceLLM: VoiceLLMConfig(rows: [:]), authoringLLM: AuthoringLLMConfig(rows: [:]),
            agent: AgentConfig(rows: [:]), app: AppConfig(rows: [:])
        )
        #expect(fromNothing == fresh)
    }

    /// A value this build cannot read costs that value and nothing beside it.
    @Test("an unreadable value costs its own field, not its neighbours")
    func unreadableValueCostsOnlyItself() {
        let config = VoiceLLMConfig(rows: [
            "modelChoice": "somethingFromTheFuture",
            "voiceEndpointModel": "mercury-2.5",
            "voiceEndpointEffort": "low",
        ])
        #expect(config.modelChoice == .claudeHaiku, "the default, not a crash")
        #expect(config.voiceEndpointModel == "mercury-2.5")
        #expect(config.voiceEndpointEffort == .low)
    }

    // MARK: - What lives where

    /// Named explicitly so that moving a field between configs is a visible change rather than a silent one,
    /// and so the sixth domain's contents are on the record: none of these is a model element, which is why
    /// they are not forced into one of the owner's five.
    @Test("the app config holds exactly what is not a model element")
    func appConfigHoldsWhatIsNotAModel() {
        #expect(Set(AppConfig.fieldNames) == [
            "smartTurnEnabled", "smartTurnModelPath", "debugMode",
            "explainBeforeMerge", "explainBeforeImplement",
            "workingMemoryEffort", "workingMemoryModel", "knowledgeBaseEffort",
            "noSpeechTimeoutSeconds",
        ])
    }

    @Test("the no-speech timeout round-trips through app config")
    func noSpeechTimeoutRoundTrips() {
        let config = AppConfig(rows: ["noSpeechTimeoutSeconds": "120"])
        #expect(config.noSpeechTimeoutSeconds == 120)
        #expect(config.rows["noSpeechTimeoutSeconds"] == "120")

        let assembled = VoiceTuningSettings(
            asr: ASRConfig(rows: [:]), tts: TTSConfig(rows: [:]),
            voiceLLM: VoiceLLMConfig(rows: [:]), authoringLLM: AuthoringLLMConfig(rows: [:]),
            agent: AgentConfig(rows: [:]), app: config
        )
        #expect(assembled.noSpeechTimeoutSeconds == 120)
    }

    @Test("the two endpoint lanes stay in their own configs")
    func endpointLanesAreSeparate() {
        #expect(VoiceLLMConfig.fieldNames.contains("voiceEndpointBaseURL"))
        #expect(AuthoringLLMConfig.fieldNames.contains("authoringEndpointBaseURL"))
        #expect(!VoiceLLMConfig.fieldNames.contains("authoringEndpointBaseURL"))
        #expect(!AuthoringLLMConfig.fieldNames.contains("voiceEndpointBaseURL"))
    }
}
