import Foundation
import Testing
@testable import Base
@testable import Perceive
@testable import TestSupport

/// Every assertion about what `VADProcessor` EMITS reads tap index **1** — a plain pass-through processor
/// placed immediately downstream — not tap index 0.
struct VADProcessorTests {

    // MARK: - Doubles

    /// Classifies from a queued script of `Bool`s, one per `classify` call.
    actor ScriptedClassifier: VoiceActivityClassifying {
        private var script: [Bool]
        private(set) var callCount = 0
        init(_ script: [Bool]) { self.script = script }
        func classify(_ audio: CapturedAudio) async throws -> Bool {
            callCount += 1
            guard !script.isEmpty else {
                throw NSError(domain: "ScriptedClassifier", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "script exhausted after \(callCount) calls",
                ])
            }
            return script.removeFirst()
        }
    }

    /// A clock this test drives by hand, decoupled from wall time — the seam Q3 built (`ScriptedClock`) is a
    /// type any processor test may instantiate; this one is VADProcessor's own instance so the test can step
    /// it deterministically between chunks, at the production cadence (256ms,
    /// `MicrophoneCapture.continuousChunkSamples`).
    actor FakeClock {
        private(set) var value: TimeInterval = 0
        func advance(_ seconds: TimeInterval) { value += seconds }
        func read() -> TimeInterval { value }
    }

    static let chunkSeconds: TimeInterval = 0.256

    static func audioFrame() -> AudioFrame {
        AudioFrame(audio: CapturedAudio(samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000))
    }

    /// Two nodes: `VADProcessor` under test, then a plain pass-through whose tap is what every assertion
    /// about VAD's OUTPUT reads (index 1).
    static func make(
        script: [Bool],
        confirmer: (any TurnConfirming)? = nil,
        tier: TurnDetectionTier = .three,
        tuning: TurnDetectionTuning = TurnDetectionTuning(candidateSilence: 0.9)
    ) async -> (pipeline: ScriptedPipeline, classifier: ScriptedClassifier, clock: FakeClock) {
        let classifier = ScriptedClassifier(script)
        let clock = FakeClock()
        let vad = VADProcessor(
            classifier: classifier,
            confirmer: confirmer,
            tier: tier,
            tuning: tuning,
            clock: { await clock.read() }
        )
        let pipeline = await ScriptedPipeline.make([vad, PassThroughProcessor()], names: ["vad", "sink"])
        return (pipeline, classifier, clock)
    }

    /// Pushes one chunk and advances the clock by one production-cadence tick beforehand — the clock moves
    /// BETWEEN chunks, not within one.
    static func pushChunk(_ pipeline: ScriptedPipeline, clock: FakeClock) async {
        await clock.advance(chunkSeconds)
        await pipeline.push(audioFrame())
    }

    @Test("a Tier-2 confirmer veto keeps a mid-sentence pause open")
    func smartTurnVetoKeepsTheTurnOpen() async {
        let confirmer = ScriptedConfirmer(answers: [false])
        let (pipeline, _, clock) = await Self.make(
            script: [true, false],
            confirmer: confirmer,
            tier: .two,
            tuning: TurnDetectionTuning(candidateSilence: 0.2, maximumSilence: 2.5)
        )

        await Self.pushChunk(pipeline, clock: clock) // speech opens the turn
        await Self.pushChunk(pipeline, clock: clock) // 256 ms candidate pause

        let downstream = await pipeline.types(at: 1)
        #expect(downstream.contains("UserStartedSpeakingFrame"))
        #expect(!downstream.contains("UserStoppedSpeakingFrame"),
                "a semantic veto must hold the turn beyond the candidate pause")
    }

    // MARK: - The silent-room Critical

    @Test("a silent room never emits UserStoppedSpeakingFrame, traced chunk by chunk")
    func silentRoomNeverStopsATurnThatNeverStarted() async throws {
        // 40 chunks of continuous silence — over 10s at the production cadence, comfortably past the 900ms
        // candidate threshold IF the detector were ever consulted at all.
        let script = [Bool](repeating: false, count: 40)
        let (pipeline, classifier, clock) = await Self.make(script: script)

        for index in script.indices {
            await Self.pushChunk(pipeline, clock: clock)
            let downstream = await pipeline.types(at: 1)
            #expect(
                !downstream.contains("UserStoppedSpeakingFrame"),
                "chunk \(index): must not have produced a stop — the front gate never opened"
            )
            #expect(!downstream.contains("UserStartedSpeakingFrame"), "chunk \(index): must not have opened a turn either")
        }

        let calls = await classifier.callCount
        #expect(calls == script.count, "every chunk must still reach the classifier")

        let downstream = await pipeline.types(at: 1)
        #expect(downstream.filter { $0 == "AudioFrame" }.count == script.count, "every chunk is still forwarded even while silent")
        #expect(downstream.filter { $0 == "VoiceActivityFrame" }.count == script.count, "every chunk is still classified and reported")
        #expect(!downstream.contains("UserStoppedSpeakingFrame"))
        #expect(!downstream.contains("UserStartedSpeakingFrame"))
    }

    // MARK: - 900ms, not 1.3s

    @Test("1,1,1,0,0,0,0 stops at 900ms of zeros, not 1.3s")
    func stopsAt900MillisecondsOfSilenceNotLater() async throws {
        let script = [true, true, true, false, false, false, false]
        let (pipeline, _, clock) = await Self.make(script: script)

        for _ in script {
            await Self.pushChunk(pipeline, clock: clock)
        }

        let types = await pipeline.types(at: 1)
        let stopCount = types.filter { $0 == "UserStoppedSpeakingFrame" }.count
        #expect(stopCount == 1, "exactly one stop over the whole script")

        // Three speech chunks (768ms) then silence: the 4th zero chunk crosses 4*256ms = 1024ms >= 900ms.
        guard let stopIndex = types.firstIndex(of: "UserStoppedSpeakingFrame") else {
            Issue.record("no UserStoppedSpeakingFrame emitted at all — cannot check timing")
            return
        }
        // One AudioFrame reaches the sink per chunk pushed; the stop must land on the 4th silence chunk (the
        // 7th chunk overall), not later.
        let audioFramesBeforeStop = types[..<stopIndex].filter { $0 == "AudioFrame" }.count
        #expect(audioFramesBeforeStop == 7, "the stop is emitted while handling the 7th (last) chunk of this script")
    }

    // MARK: - The 30s cap and immediate re-arm

    @Test("31s of continuous speech emits .cap, and the very next chunk opens a new turn")
    func capEmitsAndImmediatelyRearms() async throws {
        // 256ms chunks: 31s / 0.256s ≈ 122 chunks of continuous speech.
        let chunkCount = 122
        let script = [Bool](repeating: true, count: chunkCount + 1) // +1: the chunk after the cap
        let (pipeline, _, clock) = await Self.make(script: script)

        for _ in script {
            await Self.pushChunk(pipeline, clock: clock)
        }

        let frames = await pipeline.frames(at: 1)
        let stops = frames.compactMap { $0 as? UserStoppedSpeakingFrame }
        #expect(stops.count == 1, "exactly one cap over 31s of unbroken speech")
        #expect(stops.first?.reason == .cap, "31s of continuous speech (no silence) can only stop via the cap")

        let starts = frames.filter { $0 is UserStartedSpeakingFrame }.count
        #expect(starts == 2, "the original turn opens once, and the re-arm opens a second turn on the very next chunk")

        // The re-arm must be IMMEDIATE — no post-cap audio dropped waiting for a pause.
        let voiceActivityCount = frames.filter { $0 is VoiceActivityFrame }.count
        #expect(voiceActivityCount == script.count, "no chunk was skipped, including the one immediately after the cap")

        let audioCount = frames.filter { $0 is AudioFrame }.count
        #expect(audioCount == script.count, "no chunk's audio was dropped either, including the one right after the cap")
    }

    // MARK: - Interruption reset semantics

    @Test("a manual stop clears sawSpeech and the silence clock")
    func manualStopResetsOnsetAndSilence() async throws {
        // Open a turn, run it into some (sub-threshold) silence, interrupt mid-turn, then push one more speech chunk.
        let script = [true, false, false, true]
        let (pipeline, _, clock) = await Self.make(script: script)

        for _ in 0..<3 {
            await Self.pushChunk(pipeline, clock: clock)
        }
        // Not yet 900ms of silence (2 * 256ms = 512ms) — no stop yet, but the turn did open.
        var types = await pipeline.types(at: 1)
        #expect(!types.contains("UserStoppedSpeakingFrame"))
        #expect(types.contains("UserStartedSpeakingFrame"))

        await pipeline.pipeline.interrupt(reason: .stopped)
        await pipeline.settle()

        // A fresh above-threshold chunk after the interruption must open a BRAND NEW turn (onsetGate was
        // reset by `interrupted(push:)`) rather than resuming the one that was cut off.
        await Self.pushChunk(pipeline, clock: clock)
        types = await pipeline.types(at: 1)
        let startCount = types.filter { $0 == "UserStartedSpeakingFrame" }.count
        #expect(startCount == 2, "the post-stop speech chunk opens a SECOND turn")
    }

    @Test("a barge-in keeps its already-heard speech open until its silence endpoint")
    func bargeInPreservesOnsetForTheInterruptedUtterance() async throws {
        // The first speech chunk opened the barge-in utterance before the interruption gate fired.
        let script = [true, false, false, false, false, false]
        let (pipeline, _, clock) = await Self.make(script: script)

        await Self.pushChunk(pipeline, clock: clock)
        await pipeline.pipeline.interrupt(reason: .bargeIn)
        await pipeline.settle()
        for _ in 0..<5 { await Self.pushChunk(pipeline, clock: clock) }

        let types = await pipeline.types(at: 1)
        #expect(types.filter { $0 == "UserStartedSpeakingFrame" }.count == 1)
        #expect(types.filter { $0 == "UserStoppedSpeakingFrame" }.count == 1)
    }

    /// The person's words ended their turn at the VAD (Smart Turn 0.99), and the barge-in the same words
    /// raised flushed that `UserStoppedSpeakingFrame` before it reached the ASR.
    @Test("a barge-in after the VAD's own turn end still ends the turn on the silence after it")
    func bargeInAfterAFlushedTurnEndEndsTheTurnOnSilence() async throws {
        // speech, 4 x 256 ms silence (turn end at 900 ms), then the barge-in, then only silence.
        let script = [true, false, false, false, false, false, false, false, false, false]
        let (pipeline, _, clock) = await Self.make(script: script)

        for _ in 0..<5 { await Self.pushChunk(pipeline, clock: clock) }
        var types = await pipeline.types(at: 1)
        #expect(types.filter { $0 == "UserStoppedSpeakingFrame" }.count == 1)

        await pipeline.pipeline.interrupt(reason: .bargeIn)
        await pipeline.settle()
        for _ in 0..<5 { await Self.pushChunk(pipeline, clock: clock) }

        types = await pipeline.types(at: 1)
        #expect(types.filter { $0 == "UserStoppedSpeakingFrame" }.count == 2,
                "the silent tail after the barge-in must end the interrupted turn")
    }

    @Test("barge-in, then speech, then silence ends the turn once")
    func bargeInThenSpeechThenSilenceEndsTheTurn() async throws {
        let script = [true, false, false, false, false, true, false, false, false, false, false]
        let (pipeline, _, clock) = await Self.make(script: script)

        for _ in 0..<5 { await Self.pushChunk(pipeline, clock: clock) }
        await pipeline.pipeline.interrupt(reason: .bargeIn)
        await pipeline.settle()
        for _ in 0..<6 { await Self.pushChunk(pipeline, clock: clock) }

        let types = await pipeline.types(at: 1)
        #expect(types.filter { $0 == "UserStoppedSpeakingFrame" }.count == 2)
    }

    // MARK: - AudioFrame forwarded in every case

    /// Mutation note.
    @Test("AudioFrame is forwarded in every case, including while silent")
    func audioAlwaysForwarded() async throws {
        let script = [false, false, true, false, true, true]
        let (pipeline, _, clock) = await Self.make(script: script)

        for _ in script {
            await Self.pushChunk(pipeline, clock: clock)
        }

        let downstream = await pipeline.types(at: 1)
        let audioCount = downstream.filter { $0 == "AudioFrame" }.count
        #expect(audioCount == script.count, "one AudioFrame forwarded downstream per chunk pushed, regardless of speech/silence")

        // The positive half.
        let paired = downstream.filter { $0 == "AudioFrame" || $0 == "VoiceActivityFrame" }
        let expected = script.flatMap { _ in ["AudioFrame", "VoiceActivityFrame"] }
        #expect(paired == expected,
                "each chunk's forwarded audio must be followed by this processor's own verdict for it, got \(paired)")
    }
}
