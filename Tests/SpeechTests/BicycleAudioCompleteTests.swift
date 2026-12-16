import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

extension BicycleCloudSpeechSessionTests {

    @Test("item 1: text after input_text.end is never sent, and is reported cut")
    func noTextAfterInputEnd() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let reports = Reports()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "One.", isMidSentence: false))
        await session.finish(onPlaybackFinished: {})
        await session.enqueue(SpeechChunk(text: "Late.", isMidSentence: false),
                              tag: UtteranceTag(id: 2, owner: nil, text: "Late.")) { reports.add($0) }
        let sent = socket.sentMessages
        let end = try #require(sent.firstIndex { $0.contains(#""type":"input_text.end""#) })
        #expect(!sent[end...].contains { $0.contains(#""type":"input_text.append""#) }, "\(sent)")
        #expect(reports.all.map(\.outcome) == [.cut], "\(reports.all)")
    }

    @Test("item 3: a reply that announces audio_complete is drained only after reply.audio_complete")
    func drainedWaitsForAudioComplete() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let drained = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Short phrase.", isMidSentence: false))
        socket.pushEvent(#"{"type":"response.started","reply":1,"audio":{"encoding":"pcm_s16le","sample_rate":24000,"channels":1},"audio_complete":true}"#)
        Self.pushAudio(socket, buffers: 2, seconds: 0.5)
        try await Self.waitUntil("reply 1 audio") { sink.scheduledSamples.count == 2 }
        await session.finish(onPlaybackFinished: {}, onDrained: { drained.bump() })
        sink.drain()
        // Longer than the quiet window: the announcement is what counts.
        try await Task.sleep(for: .milliseconds(600))
        #expect(drained.value == 0, "a delivery gap is not the end of the audio")
        socket.pushEvent(#"{"type":"reply.audio_complete","reply":1}"#)
        try await Self.waitUntil("the drained report") { drained.value == 1 }
    }

    @Test("item 3: without audio_complete, an empty device is drained only after 400 ms with no new frame")
    func drainedWaitsForQuietWindow() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let drained = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Short phrase.", isMidSentence: false))
        socket.pushResponseStarted(reply: 1)
        Self.pushAudio(socket, buffers: 1, seconds: 0.5)
        try await Self.waitUntil("first frame") { sink.scheduledSamples.count == 1 }
        await session.finish(onPlaybackFinished: {}, onDrained: { drained.bump() })
        sink.drain()
        try await Task.sleep(for: .milliseconds(100))
        #expect(drained.value == 0, "the device ran dry 0.1 s after the last frame: a gap, not the end")
        Self.pushAudio(socket, buffers: 1, seconds: 0.5)
        try await Self.waitUntil("second frame") { sink.scheduledSamples.count == 2 }
        sink.drain()
        try await Task.sleep(for: .milliseconds(150))
        #expect(drained.value == 0)
        try await Self.waitUntil("the drained report") { drained.value == 1 }
    }
}

extension BicycleCloudSpeechSessionTests {

    @Test("fix round 3 item 6: a reply in a delivery gap is cut, not reported played out, when the next reply begins")
    func gapIsNotPlayedOutAtNextBegin() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let reports = Reports()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Short phrase.", isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: "Short phrase.")) { reports.add($0) }
        await session.finish(onPlaybackFinished: {})
        socket.pushEvent(#"{"type":"response.started","reply":1,"audio":{"encoding":"pcm_s16le","sample_rate":24000,"channels":1},"audio_complete":true}"#)
        Self.pushAudio(socket, buffers: 2, seconds: 0.5)
        try await Self.waitUntil("reply 1 audio") { sink.scheduledSamples.count == 2 }
        sink.drain()   // the device is empty, but reply.audio_complete has not come

        #expect(await session.beginReply(voice: "diana", onStart: {}))

        try await Self.waitUntil("reply 1's report") { reports.all.count == 1 }
        #expect(reports.all.first?.outcome == .cut,
                "a reply whose audio had not all arrived was not heard to its end, got \(reports.all)")
    }
}
