import Testing
@testable import Base
@testable import Perceive
@testable import TestSupport

private enum PlaybackControl: Frame {
    case start
}

private actor PlaybackStub: FrameProcessor {
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard let control = frame as? PlaybackControl else { return .pass }
        switch control {
        case .start:
            break
        }
        await push(TTSStartedFrame(), .upstream)
        return .consumed
    }
}

@Suite("Playback interruption")
struct PlaybackInterruptionTests {
    @Test("VAD leaves playback unchanged until meaningful text cuts it")
    func vadAndTranscriptMustBothBePresent() async throws {
        let controller = InterruptionController()
        let pipeline = await ScriptedPipeline.make(
            [controller, PlaybackStub()],
            names: ["controller", "playback"]
        )
        await pipeline.push(PlaybackControl.start)

        await pipeline.push(VoiceActivityFrame(probability: 1, isAboveThreshold: true))
        await pipeline.push(UserStartedSpeakingFrame())
        await pipeline.settle()
        #expect(await pipeline.tail.interruptions == 0,
                "VAD onset alone must leave playback running at full volume")

        await pipeline.push(InterimTranscriptionFrame(text: "please stop"))
        await pipeline.settle()
        #expect(await pipeline.tail.interruptions == 1,
                "recent VAD plus meaningful text must cut playback")
    }
}
