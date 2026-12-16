import Foundation
import Testing
@testable import Base
@testable import Runtime

/// Which PocketTTS voice speaks.
struct PocketTTSVoiceTests {

    @Test("the catalogue is the 26 packs that actually ship")
    func catalogueMatchesTheLanguagePack() {
        #expect(PocketTTSVoice.all.count == 26)
        // The `.bin` and `.model` files beside them in constants_bin are not voices; listing one would offer
        // a choice that fails to load.
        #expect(!PocketTTSVoice.all.contains { $0.id.hasSuffix(".bin") })
        for voice in PocketTTSVoice.all {
            #expect(!voice.id.isEmpty)
            #expect(!voice.displayName.isEmpty)
        }
        #expect(Set(PocketTTSVoice.all.map(\.id)).count == PocketTTSVoice.all.count,
                "a duplicate voice id would draw the same row twice")
    }

    /// Whatever FluidAudio would have used with nobody choosing.
    @Test("the default is the voice FluidAudio was already using")
    func defaultIsTodaysVoice() {
        #expect(PocketTTSVoice.defaultID == "alba")
        #expect(PocketTTSVoice.all.contains { $0.id == PocketTTSVoice.defaultID })
        #expect(TTSConfig().ttsVoice == PocketTTSVoice.defaultID)
        #expect(VoiceTuningSettings(firstChunkCharacters: 40).ttsVoice
                == PocketTTSVoice.defaultID)
    }

    @Test("the voice round-trips through the speech-out config's rows")
    func voiceRoundTrips() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, ttsVoice: "eponine")
        let config = TTSConfig(settings)
        #expect(config.ttsVoice == "eponine")
        #expect(TTSConfig(rows: config.rows) == config)
        #expect(TTSConfig.fieldNames.contains("ttsVoice"))
    }

    /// Every settings file on disk predates this key and must load as the voice the app already used, not as
    /// an empty id PocketTTS would reject.
    @Test("a settings file written before the voice key loads as the default")
    func absentKeyDecodesAsTheDefault() throws {
        let json = Data(#"{"firstChunkCharacters":40}"#.utf8)
        let decoded = try JSONDecoder().decode(VoiceTuningSettings.self, from: json)
        #expect(decoded.ttsVoice == PocketTTSVoice.defaultID)
        #expect(TTSConfig(rows: [:]).ttsVoice == PocketTTSVoice.defaultID)
    }

    /// A cleared or unknown id would reach `PocketTtsManager` and fail to load a voice pack, which is a
    /// silent fall back to the system voice mid-conversation rather than an error anyone can read.
    @Test("an empty or unrecognised voice falls back rather than being sent")
    func unknownVoiceFallsBack() {
        #expect(VoiceTuningSettings(firstChunkCharacters: 40, ttsVoice: "   ").ttsVoice
                == PocketTTSVoice.defaultID)
        #expect(VoiceTuningSettings(firstChunkCharacters: 40, ttsVoice: "not-a-voice").ttsVoice
                == PocketTTSVoice.defaultID)
        #expect(TTSConfig(rows: ["ttsVoice": "not-a-voice"]).ttsVoice
                == PocketTTSVoice.defaultID)
    }

    /// That is a managed-cloud voice the Nari we host does not have, so the Bicycle catalogue shrank to the
    /// one id both backends answer to and "diana" now resolves away.
    @Test("a Bicycle Cloud voice is retained rather than resolved as a PocketTTS pack")
    func bicycleCloudVoiceRoundTrips() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, ttsEngine: .bicycle,
                                           ttsVoice: BicycleCloudVoice.defaultID)
        #expect(settings.ttsVoice == BicycleCloudVoice.defaultID)
        #expect(TTSConfig(settings).ttsVoice == BicycleCloudVoice.defaultID)
        #expect(settings.ttsVoice != PocketTTSVoice.defaultID)
    }

    /// The sample line is what makes the picker usable — a voice name tells you nothing — so the phrase has
    /// to be real text, short enough that nobody waits through it.
    @Test("the sample phrase is short and says something")
    func samplePhraseIsUsable() {
        #expect(!PocketTTSVoice.samplePhrase.isEmpty)
        #expect(PocketTTSVoice.samplePhrase.count < 120)
    }
}
