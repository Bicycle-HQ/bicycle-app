import XCTest
@testable import Base
@testable import Perceive
@testable import TestSupport

// Two barge-ins, one pattern: the gate fires on a correctly-decoded partial ("how many"), the ASR is then
// reset and the preserved audio replayed — and the replayed audio contributes ZERO tokens, so the final
// transcript starts mid-sentence ("does have i already sent"). `.stopped` / `.superseded` keep the reset —
// there the half-turn's text genuinely must not leak.

/// Tracks resets, appends, and a growing volatile transcript, so a test can tell "the session survived" from
/// "the session was rebuilt".
actor ContinuityTranscriber: StreamingTranscribing {
    private(set) var resetCount = 0
    private(set) var appendedCount = 0
    private var volatile: String

    init(volatile: String = "") {
        self.volatile = volatile
    }

    /// Live decoding after this point contributes only `tail` — the way a real session decodes only what it
    /// hears after a reset destroyed its accumulated head.
    func decodeLive(_ tail: String) {
        volatile = volatile.isEmpty ? tail : volatile + tail
    }

    func append(_ audio: CapturedAudio) async throws { appendedCount += 1 }
    func volatileTranscript() async -> String { volatile }

    /// Confirms whatever the session has accumulated — empty if a reset destroyed it.
    func confirmTranscript() async throws -> String { volatile }

    func reset() async {
        resetCount += 1
        volatile = ""
    }
}

private func chunk() -> AudioFrame {
    AudioFrame(audio: CapturedAudio(samples: [Float](repeating: 0.03, count: 160), sampleRate: 16_000))
}

final class BargeInContinuityTests: XCTestCase {

    /// The core of the fix: a barge-in must not destroy the warm session.
    func testBargeInDoesNotResetTheTranscriber() async {
        let transcriber = ContinuityTranscriber(volatile: "how many")
        let pipeline = await ScriptedPipeline.make([
            ASRProcessor(transcriber: transcriber),
            PassThroughProcessor(),
        ])

        await pipeline.push(chunk())
        await pipeline.push(UserStartedSpeakingFrame())
        await pipeline.settle()

        let appendsBeforeInterrupt = await transcriber.appendedCount

        await pipeline.pipeline.interrupt(reason: .bargeIn)
        await pipeline.settle()

        let resets = await transcriber.resetCount
        XCTAssertEqual(resets, 0, "a barge-in rebuilt the session whose decode it needed")

        let appendsAfterInterrupt = await transcriber.appendedCount
        XCTAssertEqual(
            appendsAfterInterrupt, appendsBeforeInterrupt,
            "a barge-in replayed audio into a session that never lost it"
        )
    }

    /// End to end: the words decoded BEFORE the barge-in must survive into the confirmed transcript — this is
    /// the "first few words are missing" symptom, inverted.
    func testTheHeadOfAnInterruptingUtteranceSurvivesToTheTranscript() async {
        let transcriber = ContinuityTranscriber(volatile: "how many")
        let pipeline = await ScriptedPipeline.make([
            ASRProcessor(transcriber: transcriber),
            PassThroughProcessor(),
        ])

        await pipeline.push(chunk())
        await pipeline.push(UserStartedSpeakingFrame())
        await pipeline.settle()
        await pipeline.pipeline.interrupt(reason: .bargeIn)
        await pipeline.settle()

        // The user keeps talking; live decoding contributes only the TAIL.
        await transcriber.decodeLive(" messages have i already sent")
        await pipeline.push(chunk())
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        await pipeline.settle()

        let transcripts = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        XCTAssertEqual(
            transcripts.map(\.text), ["how many messages have i already sent"],
            "the pre-barge-in head was lost from the confirmed transcript"
        )
    }

    /// The reasons that DO mean "this text must die" still reset.
    func testStoppedAndSupersededStillResetTheTranscriber() async {
        for reason in [InterruptionReason.stopped, .superseded] {
            let transcriber = ContinuityTranscriber(volatile: "half a sentence")
            let pipeline = await ScriptedPipeline.make([
                ASRProcessor(transcriber: transcriber),
                PassThroughProcessor(),
            ])

            await pipeline.push(chunk())
            await pipeline.settle()
            await pipeline.pipeline.interrupt(reason: reason)
            await pipeline.settle()

            let resets = await transcriber.resetCount
            XCTAssertEqual(resets, 1, "\(reason) must still discard the volatile transcript")
        }
    }
}
