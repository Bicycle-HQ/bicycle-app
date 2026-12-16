import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// Bicycle's estimated starts once all a reply's audio is in, and the queue asking for no start a chunk does not need.

extension BicycleCloudSpeechSessionTests {

    @Test("estimate: once all the reply's audio is in, a text starts at its share of it, at any speaking rate")
    func estimateByShareOnceAllAudioIsIn() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let second = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        // 22 characters; text 1 starts at 13. 18000 samples is 0.75 s: at 14 a second only 10.5 characters,
        // so the fallback rate never reaches text 1 although every sample of it plays.
        await session.enqueue(SpeechChunk(text: "Hello there.", isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: "Hello there."),
                              onStarted: {}, onPlayed: { _ in })
        await session.enqueue(SpeechChunk(text: "Next one.", isMidSentence: false),
                              tag: UtteranceTag(id: 2, owner: nil, text: "Next one."),
                              onStarted: { second.bump() }, onPlayed: { _ in })
        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.silence(12_000)))
        socket.push(.binary(Self.silence(6_000)))
        socket.pushReplyDone(reply: 1)
        try await Self.waitUntil("two buffers scheduled") { sink.scheduledSamples.count == 2 }
        try? await Task.sleep(for: .milliseconds(100))   // reply.done lands after the audio

        sink.drainFirst(1)   // 12000 of 18000 played: past 13 ÷ 22 of the reply
        #expect(second.value == 1, "text 1 starts at its share of the audio")
    }
}

extension SpeechQueueTests {
    @Test("a streamed chunk with no start asked for takes the player's onPlayed-only entry")
    func startlessChunkTakesThePlainEntry() async {
        let player = StartReportingStreamingPlayer()
        let queue = SpeechQueue(player: player)
        await queue.enqueue(SpeechChunk(text: "One.", isMidSentence: false), owner: nil, onStarted: {})
        await queue.enqueue(SpeechChunk(text: "Two.", isMidSentence: false), owner: nil)
        #expect(await player.texts == ["One.", "Two."])
        #expect(await player.startless == 1)
    }
}
