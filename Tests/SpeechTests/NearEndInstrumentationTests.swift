import Testing
import Foundation
@testable import Base
@testable import Perceive
@testable import TestSupport

// Step 1 — the meter, wired into the node that holds both halves of the measurement.

private final class LevelSink: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [NearEndLevelSummary] = []
    var summaries: [NearEndLevelSummary] { lock.lock(); defer { lock.unlock() }; return recorded }
    func record(_ summary: NearEndLevelSummary) { lock.lock(); recorded.append(summary); lock.unlock() }
}

@Suite("NearEndInstrumentation")
struct NearEndInstrumentationTests {

    private static func audio(_ amplitude: Float) -> AudioFrame {
        AudioFrame(audio: CapturedAudio(
            samples: [Float](repeating: amplitude, count: 4_096), sampleRate: 16_000))
    }

    @Test("the ASR reports one aggregated near-end level per window")
    func oneSummaryPerWindow() async throws {
        let sink = LevelSink()
        let asr = ASRProcessor(
            transcriber: FakeTranscriber(),
            levelWindow: 4,
            onNearEndLevel: { sink.record($0) }
        )
        let sp = await ScriptedPipeline.make([asr], names: ["asr"])

        for _ in 0..<8 { await sp.push(Self.audio(0.1)) }

        let summaries = sink.summaries
        #expect(summaries.count == 2)
        #expect(summaries.allSatisfy { $0.chunks == 4 })
        #expect(abs((summaries.first?.peakDBFS ?? 0) - -20) < 0.5)
    }

    @Test("the summary says whether a reply was playing and whether words were decoded")
    func summaryAttributesSpeakingAndPartials() async throws {
        let sink = LevelSink()
        let asr = ASRProcessor(
            transcriber: FakeTranscriber(),
            levelWindow: 2,
            onNearEndLevel: { sink.record($0) }
        )
        let sp = await ScriptedPipeline.make([asr], names: ["asr"])

        await sp.push(TTSStartedFrame())
        await sp.push(Self.audio(0.1))
        await sp.push(Self.audio(0.1))

        let first = try #require(sink.summaries.first)
        #expect(first.speakingChunks == 2, "both chunks landed while a reply was playing")
        #expect(first.textPartials == 0)
        #expect(first.emptyPartials == 2)
    }

    @Test("a reply ending is reflected in the next window's attribution")
    func stoppedReplyIsNotCountedAsSpeaking() async throws {
        let sink = LevelSink()
        let asr = ASRProcessor(
            transcriber: FakeTranscriber(),
            levelWindow: 2,
            onNearEndLevel: { sink.record($0) }
        )
        let sp = await ScriptedPipeline.make([asr], names: ["asr"])

        await sp.push(TTSStartedFrame())
        await sp.push(Self.audio(0.1))
        await sp.push(Self.audio(0.1))
        await sp.push(TTSStoppedFrame())
        await sp.push(Self.audio(0.1))
        await sp.push(Self.audio(0.1))

        let summaries = sink.summaries
        #expect(summaries.count == 2)
        #expect(summaries[0].speakingChunks == 2)
        #expect(summaries[1].speakingChunks == 0)
    }

    /// After a barge-in the log read `speaking=10` for every window until the end, because the reply's
    /// `TTSStoppedFrame` never came.
    @Test("a barge-in ends the reply for the near-end attribution")
    func bargeInClearsReplyPlaying() async throws {
        let sink = LevelSink()
        let asr = ASRProcessor(
            transcriber: FakeTranscriber(),
            levelWindow: 2,
            onNearEndLevel: { sink.record($0) }
        )
        let sp = await ScriptedPipeline.make([asr], names: ["asr"])

        await sp.push(TTSStartedFrame())
        await sp.pipeline.interrupt(reason: .bargeIn)
        await sp.settle()
        await sp.push(Self.audio(0.1))
        await sp.push(Self.audio(0.1))

        let first = try #require(sink.summaries.first)
        #expect(first.speakingChunks == 0)
    }

    @Test("the instrumentation is inert, and invisible to the partial path, without a sink")
    func defaultConstructionIsUnchanged() async throws {
        let asr = ASRProcessor(transcriber: FakeTranscriber(volatileReadings: ["hello"]))
        // Two nodes: a tap records what it RECEIVES, so the partial this node pushes downstream is only
        // visible at the node behind it.
        let sp = await ScriptedPipeline.make(
            [asr, PassThroughProcessor()], names: ["asr", "tail"])
        await sp.push(Self.audio(0.1))
        #expect(await sp.tail.frames.contains { $0 is InterimTranscriptionFrame },
                "instrumentation must not disturb the partial path")
    }
}
