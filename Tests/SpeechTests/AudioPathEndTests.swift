import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Perceive
@testable import CanvasAssembly
@testable import TestSupport

/// Past the ASR stage, `AudioFrame` and `VoiceActivityFrame` go only to the processors that read them.
@Suite("audio path ends at the ASR")
struct AudioPathEndTests {

    actor PartialTranscriber: StreamingTranscribing {
        func append(_ audio: CapturedAudio) async throws {}
        func volatileTranscript() async -> String { "hello" }
        func confirmTranscript() async throws -> String { "hello" }
        func reset() async {}
    }

    /// Records the type of every frame it is given.
    actor Recorder: FrameProcessor, AudioPathReader {
        nonisolated let readsAudioFrames: Bool
        nonisolated let readsVoiceActivity: Bool
        private(set) var types: [String] = []

        init(audio: Bool = false, activity: Bool = false) {
            readsAudioFrames = audio
            readsVoiceActivity = activity
        }

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            types.append(String(describing: type(of: frame)))
            return .pass
        }
    }

    static func audio() -> AudioFrame {
        AudioFrame(audio: CapturedAudio(samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000))
    }

    @Test("audio and voice activity stop at the ASR, except at the nodes that read them")
    func audioStopsAtTheASR() async {
        let head = Recorder()
        let probe = Recorder()
        let activityReader = Recorder(activity: true)
        let between = Recorder()
        let audioReader = Recorder(audio: true)
        let tail = Recorder()
        let pipeline = await Pipeline(processors: [
            head, ASRProcessor(transcriber: PartialTranscriber()), probe, activityReader, between, audioReader, tail,
        ])
        await pipeline.start()

        await pipeline.push(Self.audio())
        await pipeline.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        _ = await waitUntil(5) {
            let tailTypes = await tail.types
            let activity = await activityReader.types
            let audio = await audioReader.types
            return tailTypes.contains("InterimTranscriptionFrame") && activity.contains("VoiceActivityFrame")
                && audio.contains("AudioFrame")
        }

        // Before the ASR, nothing changes.
        let headTypes = await head.types
        #expect(headTypes.contains("AudioFrame") && headTypes.contains("VoiceActivityFrame"), "\(headTypes)")
        // The partial the ASR made from the audio still reaches every node.
        for (name, node) in [("probe", probe), ("between", between), ("tail", tail)] {
            let types = await node.types
            #expect(types.contains("InterimTranscriptionFrame"), "\(name): \(types)")
            #expect(!types.contains("AudioFrame"), "\(name): \(types)")
            #expect(!types.contains("VoiceActivityFrame"), "\(name): \(types)")
        }
        let activity = await activityReader.types
        #expect(activity.contains("VoiceActivityFrame") && !activity.contains("AudioFrame"), "\(activity)")
        let audio = await audioReader.types
        #expect(audio.contains("AudioFrame") && !audio.contains("VoiceActivityFrame"), "\(audio)")
        await pipeline.stop()
    }

    @Test("the nodes after the ASR that read voice activity say so")
    func readersDeclareThemselves() {
        let trace: any AudioPathReader = TraceProcessor(clock: { 0 })
        #expect(trace.readsVoiceActivity)
        #expect(!trace.readsAudioFrames)
        #expect((ASRProcessor(transcriber: PartialTranscriber()) as Any) is any AudioPathEnd)
    }
}
