import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Perceive
@testable import TestSupport

/// The interruption stage sits between the VAD and the ASR, so anything it waits on, the next chunk of audio
/// waits on too.
@Suite("the interruption stage does not hold up audio")
struct InterruptionAudioFlowTests {

    /// Records when each chunk of audio reached the ASR's transcriber.
    actor TimedTranscriber: StreamingTranscribing {
        private(set) var appendedAt: [Date] = []
        func append(_ audio: CapturedAudio) async throws { appendedAt.append(Date()) }
        func volatileTranscript() async -> String { "" }
        func confirmTranscript() async throws -> String { "" }
        func reset() async {}
    }

    /// A node after the ASR whose reset takes a second: the speaker's SpeechQueue and TTS cancel on a slow day.
    actor SlowReset: FrameProcessor {
        private(set) var resets = 0
        func process(_ frame: any Frame, push: Push) async -> FrameDisposition { .pass }
        func interrupted(push: Push) async {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            resets += 1
        }
    }

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    static func audio() -> AudioFrame {
        AudioFrame(audio: CapturedAudio(samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000))
    }

    /// How long a chunk pushed now takes to reach the transcriber.
    static func audioDelay(_ pipeline: Pipeline, _ transcriber: TimedTranscriber) async -> TimeInterval? {
        let before = await transcriber.appendedAt.count
        let pushedAt = Date()
        await pipeline.push(audio())
        _ = await waitUntil(3) { await transcriber.appendedAt.count > before }
        let appended = await transcriber.appendedAt
        guard appended.count > before else { return nil }
        return appended[before].timeIntervalSince(pushedAt)
    }

    @Test("a node whose reset takes a second does not hold audio back from the ASR after a barge-in")
    func slowResetDoesNotHoldAudio() async throws {
        let controller = InterruptionController()
        let transcriber = TimedTranscriber()
        let slow = SlowReset()
        let pipeline = await Pipeline(processors: [controller, ASRProcessor(transcriber: transcriber), slow])
        await pipeline.start()
        let bargeIns = Calls()
        await controller.setOnBargeIn { bargeIns.bump() }

        await pipeline.push(TTSStartedFrame())
        await pipeline.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        await pipeline.push(InterimTranscriptionFrame(text: "wait stop"))
        // The head has taken the interruption's epoch, so a chunk pushed now belongs to the next turn.
        _ = await waitUntil(3) { await pipeline.nodeEpochs().first == 1 }

        let delay = try #require(await Self.audioDelay(pipeline, transcriber), "the audio never reached the ASR")
        #expect(delay < 0.05, "audio waited \(Int(delay * 1000)) ms behind the slow reset")
        // The interruption still reached the slow node, and the barge-in was still reported.
        _ = await waitUntil(3) { await slow.resets == 1 }
        #expect(await slow.resets == 1)
        #expect(bargeIns.value == 1)
        #expect(await pipeline.nodeEpochs() == [1, 1, 1, 1])
        await pipeline.stop()
    }

    @Test("a slow history call on a decoded partial does not hold audio back from the ASR")
    func slowDecodedSpeechDoesNotHoldAudio() async throws {
        let controller = InterruptionController()
        let transcriber = TimedTranscriber()
        let pipeline = await Pipeline(processors: [controller, ASRProcessor(transcriber: transcriber)])
        await pipeline.start()
        let decoded = Calls()
        await controller.setOnDecodedSpeech {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            decoded.bump()
        }

        await pipeline.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        await pipeline.push(InterimTranscriptionFrame(text: "and then"))

        let delay = try #require(await Self.audioDelay(pipeline, transcriber), "the audio never reached the ASR")
        #expect(delay < 0.05, "audio waited \(Int(delay * 1000)) ms behind the history call")
        // The call still happens.
        _ = await waitUntil(3) { decoded.value == 1 }
        #expect(decoded.value == 1)
        await pipeline.stop()
    }
}
