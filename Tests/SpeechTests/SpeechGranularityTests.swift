import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage

/// The granularity setting (token / word / sentence / adaptive).
struct SpeechGranularityTests {

    private static func chunker(
        _ granularity: SpeechGranularity, engine: TTSEngineChoice = .pocket
    ) -> SpeechChunker {
        SpeechChunker(settings: VoiceTuningSettings(
            firstChunkCharacters: 40, ttsEngine: engine, speechGranularity: granularity))
    }

    @Test("token granularity speaks each delta as it arrives, whatever its size")
    func tokenEmitsPerDelta() {
        var c = Self.chunker(.token)
        #expect(c.accept("The").map(\.text) == ["The"])
        #expect(c.accept(" last thing").map(\.text) == ["last thing"])
        // Crucially it does NOT wait for a sentence — which is the whole difference from `.sentence`, and the
        // reason a person can hear it.
        #expect(c.accept(" we did.").map(\.text) == ["we did."])
    }

    @Test("word granularity emits one word per chunk, uniformly")
    func wordEmitsPerWord() {
        var c = Self.chunker(.word)
        // Delta boundaries must not survive: this arrives as one delta and must still leave as three separate words.
        #expect(c.accept("one two three ").map(\.text) == ["one", "two", "three"])
    }

    @Test("a partial word at the end of a delta is held, not spoken")
    func partialWordIsHeld() {
        var c = Self.chunker(.word)
        // "work" with no space yet could still become "working".
        #expect(c.accept("we are work").map(\.text) == ["we", "are"])
        #expect(c.accept("ing now ").map(\.text) == ["working", "now"])
    }

    @Test("a word ending on a terminator is not flagged mid-sentence")
    func terminatorEndsAWordCleanly() {
        var c = Self.chunker(.word)
        let out = c.accept("stop. go ")
        #expect(out.map(\.text) == ["stop.", "go"])
        #expect(out[0].isMidSentence == false)   // "stop." really is an end
        #expect(out[1].isMidSentence == true)    // "go" is not
    }

    @Test("sentence granularity withholds everything until a terminator")
    func sentenceWaitsForTerminator() {
        var c = Self.chunker(.sentence)
        #expect(c.accept("The last thing we did was launch Canvas").isEmpty)
        #expect(c.accept(" with tracing on. And then").map(\.text)
            == ["The last thing we did was launch Canvas with tracing on."])
    }

    @Test("an explicit choice overrides the per-engine policy")
    func explicitChoiceBeatsEnginePolicy() {
        // `.pocket` on its own means sentences-only.
        var c = Self.chunker(.token, engine: .pocket)
        #expect(c.accept("fragment").map(\.text) == ["fragment"])
    }

    @Test("adaptive reproduces the previous per-engine behaviour exactly")
    func adaptiveIsUnchanged() {
        // System: the 40-character first cut still fires.
        var system = Self.chunker(.adaptive, engine: .system)
        let first = system.accept("The last thing we did was launch Canvas with tracing")
        #expect(first.first?.text == "The last thing we did was launch Canvas")

        // Pocket: no early cut, sentences only.
        var pocket = Self.chunker(.adaptive, engine: .pocket)
        #expect(pocket.accept("The last thing we did was launch Canvas with tracing").isEmpty)
    }

    @Test("a settings file written before granularity existed decodes to adaptive")
    func missingKeyDecodesToAdaptive() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gran-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 40, "ttsEngine": "pocket"}"#.utf8).write(to: store.url)

        #expect(store.load().speechGranularity == .adaptive)
    }

    @Test("a chosen granularity survives a relaunch")
    func choiceIsDurable() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gran-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40, speechGranularity: .word))
        #expect(VoiceTuningStore(directory: dir).load().speechGranularity == .word)
    }

    @Test("every option names its consequence, so the picker can show it")
    func everyOptionExplainsItself() {
        for choice in SpeechGranularity.allCases {
            #expect(!choice.consequence.isEmpty)
            #expect(!choice.displayName.isEmpty)
        }
        // The two that sound wrong on PocketTTS must SAY so at the point of choice — a person should not have
        // to read the source to find out.
        #expect(SpeechGranularity.token.consequence.localizedCaseInsensitiveContains("pocket"))
        #expect(SpeechGranularity.word.consequence.localizedCaseInsensitiveContains("pocket"))
    }
}
