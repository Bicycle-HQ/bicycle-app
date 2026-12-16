import Testing
import Foundation
@testable import Base

/// Which canceller stands between the microphone and the recogniser is a user setting, not an environment
/// variable — the owner asked for it to sit beside the TTS and ASR choices, with its consequence written
/// where the choice is made.
@Suite("EchoCancellerChoice")
struct EchoCancellerChoiceTests {

    @Test("all five processing modes are offered, and each says what it costs")
    func consequences() {
        // VoxLock added two modes: LocalVQE + VoxLock and Apple + VoxLock.
        #expect(EchoCancellerChoice.allCases.count == 5)
        for choice in EchoCancellerChoice.allCases {
            #expect(!choice.displayName.isEmpty)
            #expect(choice.consequence.count > 40, "\(choice) needs a real sentence, not a label")
        }
        #expect(EchoCancellerChoice.apple.consequence.localizedCaseInsensitiveContains("interrupt"))
        #expect(EchoCancellerChoice.localvqe.consequence.localizedCaseInsensitiveContains("noise"))
        #expect(EchoCancellerChoice.localvqeJoint.consequence.localizedCaseInsensitiveContains("noise"))
    }

    @Test("the default is Apple — today's behaviour, byte for byte")
    func defaultIsApple() {
        // A canceller that is loaded and wired by default would change the audio path of every install on
        // upgrade, and this one turns Apple's AGC and noise suppression OFF as a side effect.
        #expect(VoiceTuningSettings(firstChunkCharacters: 40).echoCanceller == .apple)
    }

    @Test("a settings file written before this key existed still loads, as Apple")
    func legacyFileDecodes() throws {
        // Every voice-tuning.json on disk predates this field.
        let legacy = #"{"firstChunkCharacters":40,"asrModel":"eou","ttsEngine":"pocket"}"#
        let decoded = try JSONDecoder().decode(
            VoiceTuningSettings.self, from: Data(legacy.utf8))
        #expect(decoded.echoCanceller == .apple)
        #expect(decoded.asrModel == .eou)
        #expect(decoded.ttsEngine == .pocket)
    }

    @Test("the choice survives a save and a load")
    func roundTrips() throws {
        for choice in [EchoCancellerChoice.localvqe, .localvqeJoint] {
            let settings = VoiceTuningSettings(firstChunkCharacters: 40, echoCanceller: choice)
            let data = try JSONEncoder().encode(settings)
            #expect(try JSONDecoder().decode(
                VoiceTuningSettings.self, from: data).echoCanceller == choice)
        }
    }

    @Test("CANVAS_AEC overrides the setting, for measurement only")
    func environmentOverride() {
        // `VoiceCheck bargein --aec` and the owner's A/B runs set this.
        #expect(EchoCancellerChoice.resolve(environment: [:], setting: .apple) == .apple)
        #expect(EchoCancellerChoice.resolve(environment: [:], setting: .localvqe) == .localvqe)
        #expect(EchoCancellerChoice.resolve(
            environment: ["CANVAS_AEC": "localvqe"], setting: .apple) == .localvqe)
        #expect(EchoCancellerChoice.resolve(
            environment: ["CANVAS_AEC": "apple"], setting: .localvqe) == .apple)
        // Nonsense falls back to the setting rather than to a guess.
        #expect(EchoCancellerChoice.resolve(
            environment: ["CANVAS_AEC": "webrtc"], setting: .localvqe) == .localvqe)
        #expect(EchoCancellerChoice.resolve(
            environment: ["CANVAS_AEC": "  LocalVQE "], setting: .apple) == .localvqe)
        #expect(EchoCancellerChoice.resolve(
            environment: ["CANVAS_AEC": "localvqe-joint"], setting: .apple) == .localvqeJoint)
    }

    @Test("only LocalVQE turns Apple's voice processing off")
    func voiceProcessingFollowsTheChoice() {
        // The two cancellers cannot both run: Apple's gates the near end before ours ever sees it, so ours
        // would be handed silence and a reference and would faithfully cancel nothing.
        #expect(EchoCancellerChoice.apple.usesAppleVoiceProcessing)
        #expect(!EchoCancellerChoice.localvqe.usesAppleVoiceProcessing)
        #expect(!EchoCancellerChoice.localvqeJoint.usesAppleVoiceProcessing)
    }
}
