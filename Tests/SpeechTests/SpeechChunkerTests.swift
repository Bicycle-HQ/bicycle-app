import Foundation
import Testing
@testable import Base
@testable import Stage

/// `SpeechChunker` turns a stream of model text deltas into complete speakable units.
struct SpeechChunkerTests {

    /// A model that answers with a numbered plan hands the chunker "1." as a sentence of its own; the speaker
    /// then says "one." into the pause before the item it belongs to.
    @Test("a trailing list number goes out with the item it begins, not as its own utterance")
    func aListNumberStaysWithItsItem() {
        var chunker = SpeechChunker(firstChunkCharacters: 200)
        var out = chunker.accept("Here is the plan. 1. Check the seed budget. 2. Read the log. ")
        out.append(contentsOf: chunker.flush().map { [$0] } ?? [])
        #expect(out.map(\.text) == ["Here is the plan.",
                                    "1. Check the seed budget.",
                                    "2. Read the log."],
                "got \(out.map(\.text))")
    }

    @Test("a length-cut chunk is marked as a continuation, so PocketTTS does not punctuate it")
    func lengthCutChunkIsMidSentence() {
        var chunker = SpeechChunker(firstChunkCharacters: 40)
        let out = chunker.accept("The fact store is capped at thirty thousand characters")
        #expect(out.count == 1)
        // Without this flag PocketTTS capitalises it, appends a full stop it never had, and — being short —
        // pads it with silence.
        #expect(out[0].isMidSentence == true)
    }

    @Test("a chunk ending at a terminator is NOT mid-sentence")
    func sentenceEndIsNotMidSentence() {
        var chunker = SpeechChunker(firstChunkCharacters: .max)
        let out = chunker.accept("The tests are green. ")
        #expect(out.map(\.text) == ["The tests are green."])
        #expect(out[0].isMidSentence == false)
    }

    @Test("flush's tail always gets terminal prosody, even mid-clause")
    func flushTailIsNeverMidSentence() {
        var chunker = SpeechChunker(firstChunkCharacters: .max)
        _ = chunker.accept("the model stopped mid")
        // A truncated reply still deserves a sentence ending — otherwise the last thing the user hears trails
        // off as though more is coming.
        #expect(chunker.flush()?.isMidSentence == false)
    }

    @Test("the FIRST chunk leaves early, at a word boundary, without waiting for a sentence")
    func firstChunkLeavesEarly() {
        var chunker = SpeechChunker(firstChunkCharacters: 40)
        // 56 characters, no terminator anywhere.
        let out = chunker.accept("The fact store is capped at thirty thousand characters")
        #expect(out.count == 1)
        #expect(out[0].text.count <= 40)
        #expect(!out[0].text.hasSuffix(" "))
        // Never mid-word: "thirty thou" is unspeakable.
        #expect(out[0].text.split(separator: " ").last != "thou")
    }

    @Test("after the first chunk it switches to sentence boundaries")
    func laterChunksAreSentences() {
        var chunker = SpeechChunker(firstChunkCharacters: 12)
        _ = chunker.accept("Two facts were added. ")   // first chunk leaves at ~12 chars
        // From here on, audio is already playing and the buffer is growing, so full sentences cost nothing
        // and sound better than more short chunks.
        let out = chunker.accept("Both came from the last dispatched turn. And one was retired. ")
        #expect(out.map(\.text) == ["Both came from the last dispatched turn.", "And one was retired."])
    }

    // REWRITTEN from the brief's version, which called `eager.accept(text)` and `patient.accept(text)` TWICE
    // each on the SAME mutating instance — the second call re-appends `text` onto whatever each chunker had
    // left buffered from the first call, so `[0]` on that second result can index into an empty (or
    // differently-shaped) array.
    @Test("the first-chunk size is configurable, because it is the one knob users feel")
    func firstChunkSizeIsHonoured() {
        let text = "The fact store is capped at thirty thousand characters, counted rather than estimated."
        var eager = SpeechChunker(firstChunkCharacters: 20)
        var patient = SpeechChunker(firstChunkCharacters: 80)
        let eagerFirst = eager.accept(text)[0]
        let patientFirst = patient.accept(text)[0]
        #expect(eagerFirst.text.count <= 20)
        #expect(patientFirst.text.count <= 80)
        // And the eager one really is earlier — not merely differently configured.
        #expect(eagerFirst.text.count < patientFirst.text.count)
    }

    // REWRITTEN from the brief's version.
    @Test("a sentence is emitted once what follows confirms its terminator, not before")
    func emitsOnTerminator() {
        var chunker = SpeechChunker(firstChunkCharacters: .max)
        #expect(chunker.accept("The tests").isEmpty)
        // The period is the last character received so far — it stays pending rather than being spoken as a
        // possibly-premature ending.
        #expect(chunker.accept(" are green.").isEmpty)
        // The space confirms it: nothing was going to extend "green."
        #expect(chunker.accept(" All 261").map(\.text) == ["The tests are green."])
        #expect(chunker.accept(" of them.").isEmpty)
        #expect(chunker.flush()?.text == "All 261 of them.")
    }

    // REWRITTEN from the brief's version for the same reason as above: a single `accept` call whose only
    // terminator sits at the buffer's true end cannot emit within that call — it might be a decimal point.
    @Test("a decimal point is not a sentence boundary")
    func decimalIsNotABoundary() {
        var chunker = SpeechChunker()
        #expect(chunker.accept("It took 3.8 seconds.").isEmpty)
        #expect(chunker.flush()?.text == "It took 3.8 seconds.")
    }

    // REWRITTEN from the brief's version for the same reason.
    @Test("a filename is not a sentence boundary")
    func filenameIsNotABoundary() {
        var chunker = SpeechChunker()
        // "VoiceAdapters.swift" must not become "VoiceAdapters." — this is a codebase assistant; it says
        // filenames constantly.
        #expect(chunker.accept("Look at VoiceAdapters.swift now.").isEmpty)
        #expect(chunker.flush()?.text == "Look at VoiceAdapters.swift now.")
    }

    @Test("a model that never punctuates still gets spoken")
    func longRunFlushesAtTheCap() {
        // f250bd47: the first chunk's own cut moved to 80, so cap it too.
        var chunker = SpeechChunker(firstChunkCharacters: 40, maximumCharacters: 40)
        let emitted = chunker.accept(String(repeating: "word ", count: 20)).map(\.text)
        // Emitted at a WORD boundary at or before the cap, never mid-word.
        #expect(emitted.count >= 1)
        #expect(emitted.allSatisfy { $0.count <= 40 })
        #expect(!emitted.joined().contains("wor "))
    }

    @Test("flush returns the tail so the last sentence is never dropped")
    func flushReturnsTheTail() {
        var chunker = SpeechChunker()
        _ = chunker.accept("No terminator here")
        #expect(chunker.flush()?.text == "No terminator here")
        #expect(chunker.flush() == nil)
    }

    // Emitting it as soon as it's seen means a delta ending exactly on "3." — with "8 seconds." arriving next
    // — gets spoken as "It took 3." SSE deltas split wherever the provider chooses; this is the same decimal
    // requirement met at runtime instead of within one string.
    @Test("a terminator at a delta boundary waits for the next delta")
    func terminatorAtDeltaEdgeIsPending() {
        var chunker = SpeechChunker(firstChunkCharacters: .max)
        // The provider split mid-number.
        #expect(chunker.accept("It took 3.").isEmpty)
        // "8" disproves the pending period was a sentence end, but this delta's OWN trailing period is now
        // pending in exactly the same way.
        #expect(chunker.accept("8 seconds.").isEmpty)
        // Confirmed by flush: nothing else was coming.
        #expect(chunker.flush()?.text == "It took 3.8 seconds.")
    }

    @Test("a real sentence end at a delta boundary still emits, one delta later")
    func pendingTerminatorResolvesOnNextDelta() {
        var chunker = SpeechChunker(firstChunkCharacters: .max)
        #expect(chunker.accept("The tests are green.").isEmpty)
        #expect(chunker.accept(" All 283.").map(\.text) == ["The tests are green."])
        // And flush must not strand the tail.
        #expect(chunker.flush()?.text == "All 283.")
    }

    // MARK: - Engine-dependent policy

    /// The split points matter: the first sentence's terminator arrives at the *start* of delta four, which
    /// is what decides when a sentence-only policy can emit anything at all.
    static let heardReplyDeltas = [
        "The",
        " last thing we did was launch",
        " Canvas with `CANVAS_TRACE=1` so I could read your voice timings afterward",
        ". You had a couple of turns with the push-to-talk button — your second turn gave us",
        " real measurements: 676 ms for ASR, 1,377 ms for the LLM round-trip, and 511",
        " ms for synthesis and audio out, totaling 2,564 ms from when you stopped speaking",
        " to first audio.",
    ]

    private static func chunks(
        of deltas: [String], through chunker: inout SpeechChunker
    ) -> [SpeechChunk] {
        var out: [SpeechChunk] = []
        for delta in deltas { out += chunker.accept(delta) }
        if let tail = chunker.flush() { out.append(tail) }
        return out
    }

    /// The defect, pinned.
    @Test("with PocketTTS selected, no chunk is handed over mid-phrase")
    func pocketPolicyNeverEmitsAFragment() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, ttsEngine: .pocket)
        var chunker = SpeechChunker(settings: settings)
        let out = Self.chunks(of: Self.heardReplyDeltas, through: &chunker)

        #expect(!out.isEmpty)
        for chunk in out {
            #expect(chunk.isMidSentence == false)
            // The property that actually survives the trip into PocketTTS: text already ending in a
            // terminator is text `normalizeText` leaves alone.
            #expect(".!?".contains(chunk.text.last!))
        }
        // Concretely: the boundary from the log — 'The last thing we did was launch Canvas' cut at 40
        // characters, which PocketTTS then spoke as 'The last thing we did was launch Canvas.' — must be
        // gone.
        #expect(out.first?.text == "The last thing we did was launch Canvas with "
            + "`CANVAS_TRACE=1` so I could read your voice timings afterward.")
    }

    /// The other half of "engine-dependent": the system voice must not inherit PocketTTS's policy.
    @Test("with the system voice selected, the 40-character first cut is unchanged")
    func systemPolicyStillCutsEarly() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, ttsEngine: .system)
        var chunker = SpeechChunker(settings: settings)
        let out = Self.chunks(of: Self.heardReplyDeltas, through: &chunker)

        #expect(out.first?.text == "The last thing we did was launch Canvas")
        #expect(out.first?.isMidSentence == true)
    }

    /// The safety net the sentence-only policy must not lose: a model that never punctuates would otherwise
    /// produce no audio until the stream ended.
    @Test("the PocketTTS policy still has an overflow valve for unpunctuated text")
    func pocketPolicyStillHasAnOverflowValve() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, ttsEngine: .pocket)
        var chunker = SpeechChunker(settings: settings)
        let unpunctuated = String(repeating: "and then it kept going ", count: 30)
        let out = chunker.accept(unpunctuated)
        #expect(!out.isEmpty)
        #expect(out[0].text.count <= SpeechChunker.pocketOverflowCharacters)
        // Nothing is emitted before the valve's threshold, though — that is the difference from the system policy.
        var patient = SpeechChunker(settings: settings)
        #expect(patient.accept(String(unpunctuated.prefix(200))).isEmpty)
    }

    // MARK: - Newlines are formatting, not speech

    /// Model replies arrive with markdown layout in them. Newlines carry paragraphs and list structure for
    /// the eye; a speech engine has no rendering for them, so they must not reach one.
    @Test("interior newlines become a single space, so layout never reaches a speech engine")
    func interiorNewlinesBecomeSpaces() {
        var chunker = SpeechChunker(firstChunkCharacters: SpeechChunker.noEarlyCut)
        var out = chunker.accept("Here are the options:\n\nFirst, we wait.")
        out.append(contentsOf: chunker.flush().map { [$0] } ?? [])
        #expect(out.map(\.text) == ["Here are the options: First, we wait."],
                "got \(out.map(\.text))")
    }

    /// A newline is a word separator, so it cannot simply be deleted: that welds the words on either side of
    /// it into one.
    @Test("a newline between words does not weld them together")
    func newlineBetweenWordsIsNotDeleted() {
        var chunker = SpeechChunker(firstChunkCharacters: SpeechChunker.noEarlyCut)
        var out = chunker.accept("the seed\nbudget held.")
        out.append(contentsOf: chunker.flush().map { [$0] } ?? [])
        #expect(out.map(\.text) == ["the seed budget held."], "got \(out.map(\.text))")
    }

    /// Cerebras and Mercury both open their reply with "\n\n".
    @Test("a reply that opens with newlines is spoken, not passed on with them")
    func leadingNewlinesAreRemoved() {
        var chunker = SpeechChunker(firstChunkCharacters: SpeechChunker.noEarlyCut)
        var out = chunker.accept("\n\nStreaming lets the model start early.")
        out.append(contentsOf: chunker.flush().map { [$0] } ?? [])
        #expect(out.map(\.text) == ["Streaming lets the model start early."],
                "got \(out.map(\.text))")
        #expect(out.allSatisfy { !$0.text.hasPrefix(" ") && !$0.text.hasPrefix("\n") })
    }

    /// Whitespace runs collapse too.
    @Test("runs of whitespace collapse to one space")
    func whitespaceRunsCollapse() {
        var chunker = SpeechChunker(firstChunkCharacters: SpeechChunker.noEarlyCut)
        var out = chunker.accept("two    spaces\t\tand tabs.")
        out.append(contentsOf: chunker.flush().map { [$0] } ?? [])
        #expect(out.map(\.text) == ["two spaces and tabs."], "got \(out.map(\.text))")
    }

    /// The token granularity emits whatever arrived, immediately. A delta that is nothing but a newline has
    /// no audio in it and must not become an utterance.
    @Test("a whitespace-only delta produces no chunk in token granularity")
    func whitespaceOnlyDeltaProducesNoChunkWhenCutOnArrival() {
        var chunker = SpeechChunker(settings: VoiceTuningSettings(firstChunkCharacters: 40, speechGranularity: .token))
        #expect(chunker.accept("\n\n").isEmpty)
        #expect(chunker.accept("Right.").map(\.text) == ["Right."])
    }

    /// Word granularity splits on whitespace, so a newline-separated pair is two words rather than one welded token.
    @Test("word granularity treats a newline as a word separator")
    func wordGranularitySplitsOnNewline() {
        var chunker = SpeechChunker(settings: VoiceTuningSettings(firstChunkCharacters: 40, speechGranularity: .word))
        let out = chunker.accept("seed\nbudget ")
        #expect(out.map(\.text) == ["seed", "budget"], "got \(out.map(\.text))")
    }

    /// The normaliser is shared API, not an implementation detail: the Bicycle socket calls it on text that
    /// never passed through a chunker.
    @Test("speakableText is the one contract every TTS ingress shares")
    func speakableTextIsTheSharedContract() {
        #expect(SpeechChunker.speakableText("\n\nStreaming lets") == "Streaming lets")
        #expect(SpeechChunker.speakableText("the seed\nbudget") == "the seed budget")
        #expect(SpeechChunker.speakableText("\n\n").isEmpty)
        // The trailing separator survives, so the next delta does not weld onto the last word of this one.
        #expect(SpeechChunker.speakableText("Streaming lets ") == "Streaming lets ")
    }
}
