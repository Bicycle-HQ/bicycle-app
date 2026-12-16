import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage

/// The one voice-tuning knob a user can feel (Task B3b): how many characters of the reply speak before the
/// rest catches up.
struct VoiceTuningSettingsTests {

    @Test("automatic background selection keeps its router implementation private")
    func automaticBackgroundSelectionUsesProductLanguage() {
        let automatic = BackgroundModelRoutingMode.automatic

        #expect(automatic.displayName == "Automatic")
        #expect(!automatic.consequence.localizedCaseInsensitiveContains("jev"))
    }

    static func tempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("voicetuning-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("the configured first-chunk size reaches the chunker, not just the disk")
    func settingReachesTheChunker() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try store.save(VoiceTuningSettings(firstChunkCharacters: 25))

        // The outermost consequence: a chunker built the way the app builds one actually chunks at 25.
        var chunker = SpeechChunker(settings: store.load())
        let out = chunker.accept("The fact store is capped at thirty thousand characters.")
        #expect(out[0].text.count <= 25)
    }

    @Test("an out-of-range value is clamped rather than honoured")
    func rangeIsEnforced() {
        // 0 would emit a chunk per character; 100_000 would never emit one.
        #expect(VoiceTuningSettings(firstChunkCharacters: 0).firstChunkCharacters == 20)
        #expect(VoiceTuningSettings(firstChunkCharacters: 100_000).firstChunkCharacters == 160)
    }

    @Test("the clamp also applies to a hand-edited or corrupted settings file")
    func decodedValuesAreClampedToo() throws {
        // A synthesized Decodable initializer would assign the stored property directly, bypassing
        // `init(firstChunkCharacters:)`'s clamp entirely — a plausible-looking edit to `voice-tuning.json`
        // (or a future version writing wider bounds) would then reach the chunker unclamped.
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 999999}"#.utf8).write(to: store.url)

        #expect(store.load().firstChunkCharacters == 160)
    }

    @Test("with nothing saved, the same default the chunker itself uses is selected")
    func defaultsWhenNothingSaved() {
        let settings = VoiceTuningStore(directory: Self.tempDirectory()).load()
        #expect(settings.firstChunkCharacters == 80)
    }

    @Test("a chosen value survives a relaunch")
    func selectionIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(VoiceTuningSettings(firstChunkCharacters: 100))

        // A separate instance stands in for the next launch.
        #expect(VoiceTuningStore(directory: dir).load().firstChunkCharacters == 100)
    }

    @Test("no-speech timeout defaults to sixty seconds and clamps unsafe values")
    func noSpeechTimeoutDefaultAndBounds() {
        #expect(VoiceTuningSettings(firstChunkCharacters: 40).noSpeechTimeoutSeconds == 60)
        #expect(VoiceTuningSettings(firstChunkCharacters: 40,
                                    noSpeechTimeoutSeconds: 0).noSpeechTimeoutSeconds == 15)
        #expect(VoiceTuningSettings(firstChunkCharacters: 40,
                                    noSpeechTimeoutSeconds: 10_000).noSpeechTimeoutSeconds == 300)
    }

    @Test("no-speech timeout survives a relaunch")
    func noSpeechTimeoutIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try store.save(VoiceTuningSettings(firstChunkCharacters: 40,
                                           noSpeechTimeoutSeconds: 120))

        #expect(store.load().noSpeechTimeoutSeconds == 120)
    }

    // MARK: - The ASR model choice

    @Test("with nothing saved, the ASR model defaults to the multilingual one")
    func asrModelDefaultsToParakeet() {
        // Never the English-only model by default: a caller (or a settings file predating this field) that
        // never chose gets the model that cannot silently mistranscribe a language it was never told to
        // expect — not the faster one, chosen implicitly.
        let settings = VoiceTuningStore(directory: Self.tempDirectory()).load()
        #expect(settings.asrModel == .parakeet)
    }

    @Test("a chosen ASR model survives a relaunch")
    func asrModelSelectionIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40, asrModel: .eou)
        )

        #expect(VoiceTuningStore(directory: dir).load().asrModel == .eou)
    }

    @Test("a settings file written before asrModel existed still decodes, to the safe default")
    func missingAsrModelKeyDecodesToParakeet() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 40}"#.utf8).write(to: store.url)

        #expect(store.load().asrModel == .parakeet)
    }

    // MARK: -, the streaming chunk size

    @Test("with nothing saved, the streaming chunk size defaults to 160 ms")
    func chunkSizeDefaultsTo160() {
        #expect(VoiceTuningSettings(firstChunkCharacters: 40).streamingChunkSize == .ms160)
    }

    @Test("a chosen streaming chunk size survives a relaunch")
    func chunkSizeSurvivesRelaunch() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try store.save(VoiceTuningSettings(firstChunkCharacters: 40, streamingChunkSize: .ms320))

        #expect(VoiceTuningStore(directory: dir).load().streamingChunkSize == .ms320)
    }

    @Test("a settings file written before streamingChunkSize existed decodes to what it was running")
    func missingChunkSizeKeyDecodesTo160() throws {
        // Any other default would change the recogniser under someone who never chose.
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 40, "asrModel": "eou"}"#.utf8).write(to: store.url)

        let loaded = store.load()
        #expect(loaded.streamingChunkSize == .ms160)
        #expect(loaded.asrModel == .eou)
    }

    @Test("each chunk size states its latency-versus-accuracy trade, not just its number")
    func chunkSizeConsequencesNameTheTrade() {
        // The whole reason this is a setting: the trade is not knowable from "160" and "320", so the picker
        // has to say it.
        #expect(StreamingChunkSizeChoice.ms160.consequence.contains("fastest"))
        #expect(StreamingChunkSizeChoice.ms320.consequence.contains("fewer"))
        for choice in StreamingChunkSizeChoice.allCases {
            #expect(!choice.displayName.isEmpty)
        }
    }

    @Test("Nemotron's selected model variant persists and names its tradeoff")
    func nemotronChunkSizePersists() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try store.save(VoiceTuningSettings(
            firstChunkCharacters: 40, asrModel: .nemotron, nemotronChunkSize: .ms560))

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.nemotronChunkSize == .ms560)
        #expect(NemotronChunkSizeChoice.ms1120.consequence.contains("Balances"))
        for choice in NemotronChunkSizeChoice.allCases {
            #expect(!choice.displayName.isEmpty)
        }
    }

    // MARK: -, compute-unit placement

    @Test("with nothing saved, both engines ask for the Neural Engine")
    func placementsDefaultToNeuralEngine() {
        // `.all` and `.gpu` are only faster on an idle machine, and the machine this runs on has a browser
        // and a compiler on it.
        let settings = VoiceTuningSettings(firstChunkCharacters: 40)
        #expect(settings.ttsPlacement == .neuralEngine)
        #expect(settings.asrPlacement == .neuralEngine)
    }

    @Test("chosen placements survive a relaunch")
    func placementsSurviveRelaunch() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try store.save(
            VoiceTuningSettings(
                firstChunkCharacters: 40,
                ttsPlacement: .neuralEngineResident,
                asrPlacement: .neuralEngine))

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.ttsPlacement == .neuralEngineResident)
        #expect(loaded.asrPlacement == .neuralEngine)
    }

    /// An install predating these keys gets the Neural Engine, not what it was running.
    @Test("a settings file written before the placement keys existed decodes to the Neural Engine")
    func missingPlacementKeysDecodeToDefaults() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 40, "ttsEngine": "pocket"}"#.utf8).write(to: store.url)

        let loaded = store.load()
        #expect(loaded.ttsPlacement == .neuralEngine)
        #expect(loaded.asrPlacement == .neuralEngine)
        // The neighbouring field must survive the two new keys being absent.
        #expect(loaded.ttsEngine == .pocket)
    }

    @Test("every placement states why a person would pick it, not which chip it names")
    func placementConsequencesNameTheReason() {
        // The reason to move off the GPU is contention, not raw speed, and that is not guessable from the word "GPU".
        #expect(TTSPlacementChoice.gpu.consequence.contains("idle"))
        #expect(TTSPlacementChoice.neuralEngine.consequence.contains("competes"))
        #expect(ASRPlacementChoice.neuralEngine.consequence.contains("GPU"))
        for choice in TTSPlacementChoice.allCases { #expect(!choice.displayName.isEmpty) }
        for choice in ASRPlacementChoice.allCases { #expect(!choice.displayName.isEmpty) }
    }

    @Test("the three speech settings survive the config round trip, not just the file")
    func speechSettingsRoundTripThroughConfigs() {
        // Stores settings as rows per config.
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            streamingChunkSize: .ms320,
            nemotronChunkSize: .ms560,
            ttsPlacement: .neuralEngineResident,
            asrPlacement: .neuralEngine)

        let asr = ASRConfig(rows: ASRConfig(settings).rows)
        #expect(asr.streamingChunkSize == .ms320)
        #expect(asr.nemotronChunkSize == .ms560)
        #expect(asr.asrPlacement == .neuralEngine)
        #expect(TTSConfig(rows: TTSConfig(settings).rows).ttsPlacement == .neuralEngineResident)
    }

    @Test("the English-only choice names its consequence, not just its speed")
    func eouLanguageConsequenceMentionsLanguage() {
        // The point of the whole field: the trap ("pick English-only, speak Hindi, get confident nonsense")
        // must be readable from the type itself, not only from a plan document nobody sees at the moment of
        // choice.
        #expect(ASRModelChoice.eou.languageConsequence.localizedCaseInsensitiveContains("english"))
    }

    // MARK: - TTS engine choice

    @Test("with nothing saved, the TTS engine defaults to the system voice")
    func ttsEngineDefaultsToSystem() {
        // The opposite bias from `asrModel`: PocketTTS is a real download a fresh install has not paid yet,
        // so a caller that never chose must keep the voice that has always spoken, not silently switch to a
        // model that might not be on disk.
        let settings = VoiceTuningStore(directory: Self.tempDirectory()).load()
        #expect(settings.ttsEngine == .system)
    }

    @Test("a chosen TTS engine survives a relaunch")
    func ttsEngineSelectionIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40, ttsEngine: .pocket)
        )

        #expect(VoiceTuningStore(directory: dir).load().ttsEngine == .pocket)
    }

    @Test("a settings file written before ttsEngine existed still decodes, to the safe default")
    func missingTtsEngineKeyDecodesToSystem() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 40}"#.utf8).write(to: store.url)

        #expect(store.load().ttsEngine == .system)
    }

    @Test("the PocketTTS choice names its fallback, not just that it sounds better")
    func pocketConsequenceMentionsFallback() {
        // The point of the whole field: a person choosing PocketTTS must be told, at the point of choice,
        // that it can fall back — not discover it later as an unexplained voice change.
        #expect(TTSEngineChoice.pocket.consequence.localizedCaseInsensitiveContains("fall"))
    }

    // MARK: - Smart Turn (M4)

    @Test("Smart Turn is off, with no model, on a fresh install")
    func smartTurnIsOffByDefault() {
        // The 8.3 MB ONNX graph is not committed and the app does not download it, so the only honest default
        // is the one that needs no file on disk.
        let settings = VoiceTuningStore(directory: Self.tempDirectory()).load()
        #expect(!settings.smartTurnEnabled)
        #expect(settings.smartTurnModelPath == nil)
        #expect(settings.smartTurnModelURL == nil)
        #expect(!settings.debugMode)
    }

    @Test("a settings file written before Smart Turn existed still decodes")
    func missingSmartTurnKeysDecodeToOff() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 40, "asrModel": "eou"}"#.utf8).write(to: store.url)

        let loaded = store.load()
        #expect(!loaded.smartTurnEnabled)
        #expect(loaded.asrModel == .eou)   // and the pre-existing field still round-trips
    }

    @Test("the Smart Turn choice and its model path survive a relaunch")
    func smartTurnSelectionIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(
                firstChunkCharacters: 40,
                smartTurnEnabled: true,
                smartTurnModelPath: "/models/smart-turn-v3.2-cpu.onnx")
        )

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.smartTurnEnabled)
        #expect(loaded.smartTurnModelURL?.path == "/models/smart-turn-v3.2-cpu.onnx")
    }

    @Test("enabling Smart Turn without choosing a model resolves to no model")
    func enabledWithoutAPathIsNotAnError() {
        // Not a broken state — the caller falls through to the silence clock, the same degradation an absent
        // confirmer already has.
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, smartTurnEnabled: true)
        #expect(settings.smartTurnModelURL == nil)
    }

    @Test("a model path with Smart Turn switched off is not used")
    func aPathWithoutTheToggleIsInert() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            smartTurnEnabled: false,
            smartTurnModelPath: "/models/smart-turn-v3.2-cpu.onnx")
        #expect(settings.smartTurnModelURL == nil)
        // The path is REMEMBERED though, so turning the toggle back on does not make the user find the file again.
        #expect(settings.smartTurnModelPath != nil)
    }

    @Test("a blank model path is the same statement as no path")
    func aBlankPathBecomesNil() {
        // What a text field that has been typed into and cleared produces.
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40, smartTurnEnabled: true, smartTurnModelPath: "   ")
        #expect(settings.smartTurnModelPath == nil)
        #expect(settings.smartTurnModelURL == nil)
    }

    @Test("voice debug mode survives a relaunch")
    func debugModeIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try store.save(VoiceTuningSettings(firstChunkCharacters: 40, debugMode: true))

        #expect(store.load().debugMode)
    }

    // MARK: -: how much asking you want

    /// Work asks; lookups, which are read-only, go.
    @Test("with nothing saved, the dispatch policy is confirm-writes — what Canvas already did")
    func dispatchPolicyDefaultsToConfirmWrites() {
        let settings = VoiceTuningStore(directory: Self.tempDirectory()).load()
        #expect(settings.dispatchPolicy == .confirmWrites)
        #expect(VoiceTuningSettings(firstChunkCharacters: 40).dispatchPolicy == .confirmWrites)
    }

    @Test("a chosen dispatch policy survives a relaunch")
    func dispatchPolicyIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40, dispatchPolicy: .agentDecides)
        )

        #expect(VoiceTuningStore(directory: dir).load().dispatchPolicy == .agentDecides)
    }

    /// Every settings file on every machine that already has one predates this field.
    @Test("a settings file written before dispatchPolicy existed still decodes, to the safe default")
    func olderSettingsFileDecodesToConfirmWrites() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 55, "asrModel": "eou"}"#.utf8).write(to: store.url)

        let loaded = store.load()
        #expect(loaded.dispatchPolicy == .confirmWrites)
        #expect(loaded.firstChunkCharacters == 55, "the rest of the file still has to load")
        #expect(loaded.asrModel == .eou)
    }

    /// Each option is a real trade, and the sentence beside it in Settings is what makes the trade visible at
    /// the point of choice — the same discipline `ASRModelChoice.languageConsequence` follows.
    @Test("every policy names its consequence and immediate dispatch keeps permission prompts visible")
    func everyPolicyNamesItsConsequence() {
        for policy in DispatchPolicy.allCases {
            #expect(!policy.displayName.isEmpty)
            #expect(policy.consequence.count > 20, "\(policy) needs a real sentence, not a label")
        }
        #expect(DispatchPolicy.agentDecides.consequence.localizedCaseInsensitiveContains("permission"),
                "immediate dispatch must still say that concrete agent permissions can ask")
    }

    // MARK: - the background agent's permission mode

    @Test("with nothing saved, the background agent runs in auto permission mode")
    func backgroundPermissionModeDefaultsToAuto() {
        let settings = VoiceTuningStore(directory: Self.tempDirectory()).load()
        #expect(settings.backgroundPermissionMode == .auto)
        #expect(VoiceTuningSettings(firstChunkCharacters: 40).backgroundPermissionMode == .auto)
    }

    @Test("a chosen background permission mode survives a relaunch")
    func backgroundPermissionModeIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40, backgroundPermissionMode: .inherit)
        )

        #expect(VoiceTuningStore(directory: dir).load().backgroundPermissionMode == .inherit)
    }

    /// Every settings file on every machine that already has one predates this field — same rule as
    /// `dispatchPolicy`'s equivalent test.
    @Test("a settings file written before backgroundPermissionMode existed still decodes, to auto")
    func olderSettingsFileDecodesToAutoPermissionMode() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 55, "asrModel": "eou"}"#.utf8).write(to: store.url)

        let loaded = store.load()
        #expect(loaded.backgroundPermissionMode == .auto)
        #expect(loaded.firstChunkCharacters == 55, "the rest of the file still has to load")
    }

    @Test("each background permission mode names its consequence, and maps to the right CLI flag")
    func everyBackgroundPermissionModeNamesItsConsequence() {
        for mode in BackgroundPermissionMode.allCases {
            #expect(!mode.displayName.isEmpty)
            #expect(mode.consequence.count > 20, "\(mode) needs a real sentence, not a label")
        }
        #expect(BackgroundPermissionMode.auto.flagValue == "auto")
        #expect(BackgroundPermissionMode.inherit.flagValue == nil,
                "inherit is the setting that sends no --permission-mode flag at all")
    }

    // MARK: - One unknown enum value must not discard the whole file

    @Test("an unknown modelChoice falls back to the default and the rest of the file survives")
    func unknownModelChoiceKeepsEveryOtherField() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"""
        {"firstChunkCharacters": 55, "modelChoice": "customProvider", "ttsEngine": "pocket",
         "asrModel": "eou", "debugMode": true}
        """#.utf8).write(to: store.url)

        let loaded = store.load()
        #expect(loaded.modelChoice == .claudeHaiku, "an unrecognised raw value means the default")
        #expect(loaded.ttsEngine == .pocket, "and every other field keeps what the user saved")
        #expect(loaded.asrModel == .eou)
        #expect(loaded.debugMode == true)
        #expect(loaded.firstChunkCharacters == 55)
    }

    @Test("an unknown ttsEngine falls back to the default and the rest of the file survives")
    func unknownTTSEngineKeepsEveryOtherField() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"""
        {"firstChunkCharacters": 55, "ttsEngine": "elevenlabs", "asrModel": "eou",
         "dispatchPolicy": "nonsense", "backgroundPermissionMode": "nope",
         "speechGranularity": "syllable", "debugMode": true}
        """#.utf8).write(to: store.url)

        let loaded = store.load()
        #expect(loaded.ttsEngine == .system)
        #expect(loaded.dispatchPolicy == .confirmWrites)
        #expect(loaded.backgroundPermissionMode == .auto)
        #expect(loaded.speechGranularity == .adaptive)
        #expect(loaded.asrModel == .eou, "the recognised fields are untouched")
        #expect(loaded.debugMode == true)
    }

    @Test("a fully valid settings file is unchanged by the tolerant decoder")
    func validFileDecodesExactly() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        let saved = VoiceTuningSettings(
            firstChunkCharacters: 60,
            asrModel: .eou,
            ttsEngine: .pocket,
            modelChoice: .gpt41MiniAPI,
            speechGranularity: .sentence,
            smartTurnEnabled: false,
            debugMode: true,
            dispatchPolicy: .agentDecides,
            backgroundPermissionMode: .inherit)
        try store.save(saved)

        #expect(store.load() == saved)
    }

    @Test("a structurally broken file still returns defaults")
    func brokenFileReturnsDefaults() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data("this is not json at all".utf8).write(to: store.url)

        let loaded = store.load()
        #expect(loaded.firstChunkCharacters == 80)
        #expect(loaded.modelChoice == .claudeHaiku)
        #expect(loaded.ttsEngine == .system)
    }

    // MARK: - Authoring

    /// The switch that decides whether a look-up answer is written onto the canvas at all.
    @Test("with nothing saved, authoring is on and the explanation model is the default")
    func authoringDefaultsToOn() {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.authoringEnabled)
        #expect(loaded.authoringModel == "claude-sonnet-5")
    }

    @Test("the authoring switch and model survive a relaunch")
    func authoringSelectionIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40, authoringEnabled: false, authoringModel: "claude-opus-5")
        )

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(!loaded.authoringEnabled)
        #expect(loaded.authoringModel == "claude-opus-5")
    }

    /// Every settings file on every machine that already has one predates these two fields.
    @Test("a settings file written before the authoring fields existed still decodes, to the safe defaults")
    func olderSettingsFileDecodesToAuthoringOn() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 55, "asrModel": "eou", "dispatchPolicy": "agentDecides"}"#.utf8)
            .write(to: store.url)

        let loaded = store.load()
        #expect(loaded.authoringEnabled)
        #expect(loaded.authoringModel == "claude-sonnet-5")
        #expect(loaded.firstChunkCharacters == 55, "the rest of the file still has to load")
        #expect(loaded.asrModel == .eou)
        #expect(loaded.dispatchPolicy == .agentDecides)
    }

    // MARK: -'s two checks

    /// A check that ships off is a check nobody ever sees.
    @Test("with nothing saved, both comprehension checks are on")
    func comprehensionChecksDefaultToOn() {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.explainBeforeMerge)
        #expect(loaded.explainBeforeImplement)
    }

    /// Individually switchable means individually DURABLE: someone who wants the merge check and not the
    /// implement one must still have that after a relaunch.
    @Test("each comprehension check survives a relaunch on its own")
    func comprehensionChecksAreIndependentlyDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40,
                                explainBeforeMerge: true,
                                explainBeforeImplement: false)
        )

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.explainBeforeMerge)
        #expect(!loaded.explainBeforeImplement)
    }

    /// Every settings file on every machine that already has one predates both keys.
    @Test("a settings file written before the comprehension keys existed still decodes, to both checks on")
    func olderSettingsFileDecodesToChecksOn() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 55, "authoringEnabled": false}"#.utf8)
            .write(to: store.url)

        let loaded = store.load()
        #expect(loaded.explainBeforeMerge)
        #expect(loaded.explainBeforeImplement)
        #expect(loaded.firstChunkCharacters == 55, "the rest of the file still has to load")
        #expect(!loaded.authoringEnabled)
    }

    /// A blank model box in Settings is a request for the default, not a request to send an empty model id to
    /// the provider.
    @Test("a blank explanation model falls back to the default rather than reaching the provider empty")
    func blankAuthoringModelFallsBack() {
        #expect(VoiceTuningSettings(firstChunkCharacters: 40, authoringModel: "   ").authoringModel
                == "claude-sonnet-5")
    }

    // MARK: - The dispatch dialog's defaults

    /// The owner: "we want to have default setup for it before anything that is dispatched." Every control in
    /// the dispatch dialog is pre-filled from here, so what a fresh install offers is what these four say.
    @Test("with nothing saved, the dispatch defaults are the pinned models, the model's own effort, and codex's own sandbox")
    func dispatchDefaultsWithNothingSaved() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.lookupModel == "claude-opus-5-5")
        #expect(loaded.codexLookupModel == "gpt-6-sol")
        #expect(loaded.dispatchDefaults(for: .claude).model == "claude-opus-5-5")
        #expect(loaded.dispatchDefaults(for: .codex).model == "gpt-6-sol")
        let fresh = AgentConfig(rows: [:])
        #expect(fresh.lookupModel == "claude-opus-5-5")
        #expect(fresh.codexLookupModel == "gpt-6-sol")
        #expect(ModelCatalog.Role.dispatchClaude == VoiceTuningSettings.defaultLookupModel)
        #expect(ModelCatalog.Role.dispatchCodex == VoiceTuningSettings.defaultCodexLookupModel)
        // A value someone saved stays.
        #expect(AgentConfig(rows: ["lookupModel": "claude-sonnet-5"]).lookupModel == "claude-sonnet-5")
        #expect(loaded.lookupEffort == .modelDefault)
        #expect(loaded.codexSandbox == .inherit)
    }

    /// One source each.
    @Test("the look-up model defaults are the dispatch roles, named once")
    func oneDefaultModelLiteral() {
        #expect(VoiceTuningSettings.defaultLookupModel == ModelCatalog.Role.dispatchClaude)
        #expect(VoiceTuningSettings.defaultCodexLookupModel == ModelCatalog.Role.dispatchCodex)
    }

    @Test("the four dispatch fields survive a relaunch")
    func dispatchFieldsAreDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(VoiceTuningSettings(
            firstChunkCharacters: 40,
            lookupModel: "claude-opus-5",
            codexLookupModel: "gpt-5.5",
            lookupEffort: .xhigh,
            codexSandbox: .readOnly,
            backgroundModelRoutingMode: .automatic
        ))

        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.lookupModel == "claude-opus-5")
        #expect(loaded.codexLookupModel == "gpt-5.5")
        #expect(loaded.lookupEffort == .xhigh)
        #expect(loaded.codexSandbox == .readOnly)
        #expect(loaded.backgroundModelRoutingMode == .automatic)
    }

    /// Every settings file on every machine that already has one predates all four keys — and
    /// `VoiceTuningStore.load` answers a throw with a fresh document, so a strict decode here would silently
    /// discard the user's ASR model, TTS engine and permission mode along with them.
    @Test("a settings file written before the dispatch fields existed still decodes, to the defaults")
    func olderSettingsFileDecodesToDispatchDefaults() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 55, "asrModel": "eou", "backgroundPermissionMode": "inherit"}"#.utf8)
            .write(to: store.url)

        let loaded = store.load()
        #expect(loaded.lookupModel == VoiceTuningSettings.defaultLookupModel)
        #expect(loaded.codexLookupModel == VoiceTuningSettings.defaultCodexLookupModel)
        #expect(loaded.lookupEffort == .modelDefault)
        #expect(loaded.codexSandbox == .inherit)
        #expect(loaded.firstChunkCharacters == 55, "the rest of the file still has to load")
        #expect(loaded.asrModel == .eou)
        #expect(loaded.backgroundPermissionMode == .inherit)
    }

    /// A raw value from a build that had one more case is one field lost, never the file — the same rule
    /// every other enum-typed field follows.
    @Test("an enum value this build has never heard of falls back without discarding the file")
    func unknownDispatchEnumValueFallsBack() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 60, "lookupEffort": "telepathic", "codexSandbox": "orbital"}"#.utf8)
            .write(to: store.url)

        let loaded = store.load()
        #expect(loaded.lookupEffort == .modelDefault)
        #expect(loaded.codexSandbox == .inherit)
        #expect(loaded.firstChunkCharacters == 60, "one field lost, never the file")
    }

    /// Both model boxes are text fields a person can clear, so both follow `authoringModel`'s rule: blank is
    /// a request for the default, not a request to send an empty model id to a CLI.
    @Test("a blank look-up model box falls back to the default rather than reaching the CLI empty")
    func blankLookupModelsFallBack() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, lookupModel: "  ", codexLookupModel: "\t")
        #expect(settings.lookupModel == VoiceTuningSettings.defaultLookupModel)
        #expect(settings.codexLookupModel == VoiceTuningSettings.defaultCodexLookupModel)
    }

    @Test("the dispatch defaults pick the model that belongs to the verb")
    func dispatchDefaultsPickTheModelPerVerb() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40,
                                           backgroundPermissionMode: .plan,
                                           lookupModel: "claude-fable-5-1",
                                           codexLookupModel: "gpt-5.5",
                                           lookupEffort: .high,
                                           codexLookupEffort: .medium,
                                           opencodeLookupEffort: .low,
                                           piLookupEffort: .max,
                                           codexSandbox: .workspaceWrite)

        let claude = settings.dispatchDefaults(for: .claude)
        #expect(claude.model == "claude-fable-5-1")
        #expect(claude.effort == .high)
        #expect(claude.permissionMode == .plan)
        #expect(claude.codexSandbox == .workspaceWrite)

        let codex = settings.dispatchDefaults(for: .codex)
        #expect(codex.model == "gpt-5.5", "the codex box, not the claude one")
        #expect(codex.effort == .medium)
        #expect(settings.dispatchDefaults(for: .opencode).effort == .low)
        #expect(settings.dispatchDefaults(for: .pi).effort == .max)
    }

    // MARK: - What the two CLIs actually accept

    /// The model validates this before doing any work.
    @Test("each CLI and Codex model is offered only the effort levels it accepts")
    func availableEffortsPerVerb() {
        let claude = ReasoningEffort.available(for: .claude)
        #expect(claude == [.modelDefault, .low, .medium, .high, .xhigh, .max])
        #expect(!claude.contains(.none), "claude --effort has no none")
        #expect(!claude.contains(.minimal), "claude --effort has no minimal")

        let terra = ReasoningEffort.available(for: .codex, model: ModelCatalog.ID.gpt56Terra)
        #expect(terra == [.modelDefault, .none, .low, .medium, .high, .xhigh, .max, .ultra])
        #expect(!terra.contains(.minimal), "GPT-5.6 rejects the legacy minimal spelling")

        let gpt55 = ReasoningEffort.available(for: .codex, model: ModelCatalog.ID.gpt55)
        #expect(gpt55 == [.modelDefault, .low, .medium, .high, .xhigh])

        let shared = ReasoningEffort.availableForSharedDefault(codexModel: ModelCatalog.ID.gpt56Terra)
        #expect(shared == [.modelDefault, .low, .medium, .high, .xhigh, .max])
    }

    @Test("a saved minimal choice is translated for Terra and dropped for an incompatible model")
    func legacyMinimalCompatibility() {
        #expect(ReasoningEffort.minimal.compatible(for: .codex,
                                                   model: ModelCatalog.ID.gpt56Terra) == .none)
        #expect(ReasoningEffort.minimal.flagValue(for: .codex,
                                                  model: ModelCatalog.ID.gpt56Terra) == "none")
        #expect(ReasoningEffort.minimal.flagValue(for: .codex,
                                                  model: ModelCatalog.ID.gpt55) == nil)
    }

    @Test("every effort level maps to the flag value its CLI documents, and says what it costs")
    func effortFlagValues() {
        #expect(ReasoningEffort.modelDefault.flagValue == nil, "the model default is the absent flag")
        #expect(ReasoningEffort.none.flagValue == "none")
        #expect(ReasoningEffort.minimal.flagValue == "minimal")
        #expect(ReasoningEffort.low.flagValue == "low")
        #expect(ReasoningEffort.medium.flagValue == "medium")
        #expect(ReasoningEffort.high.flagValue == "high")
        #expect(ReasoningEffort.xhigh.flagValue == "xhigh")
        #expect(ReasoningEffort.max.flagValue == "max")
        #expect(ReasoningEffort.ultra.flagValue == "ultra")
        for effort in ReasoningEffort.allCases {
            #expect(!effort.displayName.isEmpty)
            #expect(!effort.consequence.isEmpty, "a picker with no consequence line is a choice made blind")
        }
    }

    /// `.auto` and `.inherit` keep the raw values, names and flags they shipped with — a settings file on
    /// disk names them, and renaming one would silently move a person to a different permission mode.
    @Test("every permission mode maps to the flag claude documents, and the two original cases are unchanged")
    func permissionModeFlagValues() {
        #expect(BackgroundPermissionMode.auto.rawValue == "auto")
        #expect(BackgroundPermissionMode.auto.flagValue == "auto")
        #expect(BackgroundPermissionMode.auto.displayName == "Auto")
        #expect(BackgroundPermissionMode.inherit.rawValue == "inherit")
        #expect(BackgroundPermissionMode.inherit.flagValue == nil)
        #expect(BackgroundPermissionMode.inherit.displayName == "Inherit your settings")

        #expect(BackgroundPermissionMode.acceptEdits.flagValue == "acceptEdits")
        #expect(BackgroundPermissionMode.ask.flagValue == "default")
        #expect(BackgroundPermissionMode.plan.flagValue == "plan")
        #expect(BackgroundPermissionMode.bypass.flagValue == "bypassPermissions")

        #expect(BackgroundPermissionMode.allCases == [.auto, .acceptEdits, .ask, .plan, .bypass, .inherit],
                "the picker reads in this order, safest-useful first and the escape hatch last")
        for mode in BackgroundPermissionMode.allCases {
            #expect(!mode.displayName.isEmpty)
            #expect(!mode.consequence.isEmpty)
        }
        #expect(BackgroundPermissionMode.bypass.consequence.lowercased().contains("never asks"),
                "the one mode that can do anything must say so where it is chosen")
    }

    @Test("every codex sandbox maps to the mode codex documents, and says what it costs")
    func codexSandboxFlagValues() {
        #expect(CodexSandboxMode.inherit.flagValue == nil, "no -s: codex's own config governs, the 2026-08-29 default")
        #expect(CodexSandboxMode.readOnly.flagValue == "read-only")
        #expect(CodexSandboxMode.workspaceWrite.flagValue == "workspace-write")
        #expect(CodexSandboxMode.dangerFullAccess.flagValue == "danger-full-access")
        #expect(CodexSandboxMode.allCases.first == .inherit, "the default reads first")
        for mode in CodexSandboxMode.allCases {
            #expect(!mode.displayName.isEmpty)
            #expect(!mode.consequence.isEmpty)
        }
    }

    // MARK: - The Settings save() regression

    /// A settings pane that forgets a field the user set in a DIFFERENT pane is not a partial save, it is data loss.
    @Test("re-saving with one field changed keeps every other field")
    func resavingOneFieldKeepsTheRest() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        let full = VoiceTuningSettings(
            firstChunkCharacters: 77,
            asrModel: .eou,
            ttsEngine: .pocket,
            modelChoice: .gpt56LunaChatGPT,
            speechGranularity: .sentence,
            smartTurnEnabled: true,
            smartTurnModelPath: "/tmp/smart-turn.onnx",
            debugMode: true,
            dispatchPolicy: .agentDecides,
            backgroundPermissionMode: .inherit,
            authoringEnabled: false,
            explainBeforeMerge: false,
            explainBeforeImplement: true,
            authoringModel: "claude-opus-5",
            lookupModel: "claude-fable-5-1",
            codexLookupModel: "gpt-5.5",
            lookupEffort: .max,
            codexSandbox: .dangerFullAccess
        )
        try store.save(full)

        // Exactly what a Settings pane does: load, change one thing, save.
        let loaded = store.load()
        try store.save(VoiceTuningSettings(
            firstChunkCharacters: loaded.firstChunkCharacters,
            asrModel: loaded.asrModel,
            ttsEngine: loaded.ttsEngine,
            modelChoice: loaded.modelChoice,
            speechGranularity: loaded.speechGranularity,
            smartTurnEnabled: loaded.smartTurnEnabled,
            smartTurnModelPath: loaded.smartTurnModelPath,
            debugMode: loaded.debugMode,
            dispatchPolicy: loaded.dispatchPolicy,
            backgroundPermissionMode: .plan,
            authoringEnabled: loaded.authoringEnabled,
            explainBeforeMerge: loaded.explainBeforeMerge,
            explainBeforeImplement: loaded.explainBeforeImplement,
            authoringModel: loaded.authoringModel,
            lookupModel: loaded.lookupModel,
            codexLookupModel: loaded.codexLookupModel,
            lookupEffort: loaded.lookupEffort,
            codexSandbox: loaded.codexSandbox
        ))

        let after = store.load()
        #expect(after.backgroundPermissionMode == .plan, "the one field that was meant to change")
        #expect(after == VoiceTuningSettings(
            firstChunkCharacters: 77,
            asrModel: .eou,
            ttsEngine: .pocket,
            modelChoice: .gpt56LunaChatGPT,
            speechGranularity: .sentence,
            smartTurnEnabled: true,
            smartTurnModelPath: "/tmp/smart-turn.onnx",
            debugMode: true,
            dispatchPolicy: .agentDecides,
            backgroundPermissionMode: .plan,
            authoringEnabled: false,
            explainBeforeMerge: false,
            explainBeforeImplement: true,
            authoringModel: "claude-opus-5",
            lookupModel: "claude-fable-5-1",
            codexLookupModel: "gpt-5.5",
            lookupEffort: .max,
            codexSandbox: .dangerFullAccess
        ), "every other field survived the save")
    }
}
