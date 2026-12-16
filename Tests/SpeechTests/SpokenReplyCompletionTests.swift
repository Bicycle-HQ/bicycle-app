import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

private actor ContinuationPlaybackPlayer: UtterancePlaying {
    private var completion: CheckedContinuation<Void, Never>?
    private(set) var started = false
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        started = true
        onStart()
        await withCheckedContinuation { completion = $0 }
    }
    func finish() { completion?.resume(); completion = nil }
    func cancelCurrent() async { finish() }
}

private actor ContinuationCompletionCapture {
    var stopped: [TTSStoppedFrame] = []
    func add(_ frame: any Frame, direction: Direction) {
        if direction == .upstream, let frame = frame as? TTSStoppedFrame { stopped.append(frame) }
    }
}

@Suite("Spoken reply playback completion")
struct SpokenReplyCompletionTests {
    @Test("a conventional player reports reply completion after its audio, with played duration")
    func waitsForDevice() async {
        let player = ContinuationPlaybackPlayer()
        let queue = SpeechQueue(player: player)
        let sink = SpeakerSink(queue: queue, playedReplySeconds: { 1.0 }, history: nil)
        let capture = ContinuationCompletionCapture()
        let push = Push { frame, direction in await capture.add(frame, direction: direction) }
        _ = await sink.process(TTSTextFrame(chunk: SpeechChunk(text: "short answer", isMidSentence: false)), push: push)
        #expect(await waitUntil(2) { await player.started })
        _ = await sink.process(LLMResponseEndFrame(stopReason: "end_turn"), push: push)
        #expect(await capture.stopped.isEmpty)
        await player.finish()
        #expect(await waitUntil(2) { await capture.stopped.count == 1 })
        #expect(await capture.stopped.first?.playedSeconds == 1.0)
    }

    @Test("a silent response reports zero audio rather than the prior reply's counter")
    func silentResponse() async {
        let player = ContinuationPlaybackPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), playedReplySeconds: { 100 }, history: nil)
        let capture = ContinuationCompletionCapture()
        let push = Push { frame, direction in await capture.add(frame, direction: direction) }
        _ = await sink.process(LLMResponseEndFrame(stopReason: "end_turn"), push: push)
        #expect(await waitUntil(2) { await capture.stopped.count == 1 })
        #expect(await capture.stopped.first?.playedSeconds == 0)
    }
}
