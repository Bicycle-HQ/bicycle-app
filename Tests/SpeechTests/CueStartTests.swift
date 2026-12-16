import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// S3: every chunk of a streamed reply gets a start signal of its own, so a cue on a later chunk can fire when
// that chunk's audio starts.

// MARK: - SpeechChunker.bufferedCount

extension SpeechChunkerTests {
    @Test("bufferedCount is what flush would release, and reading it changes nothing (adaptive)")
    func bufferedCountAdaptive() {
        var chunker = SpeechChunker(firstChunkCharacters: 40)
        #expect(chunker.accept("Hello there, this is").isEmpty)
        #expect(chunker.bufferedCount == 20)
        #expect(chunker.bufferedCount == 20, "reading twice does not consume")
        #expect(chunker.flush()?.text.count == 20)
        #expect(chunker.bufferedCount == 0)
    }

    @Test("bufferedCount is what flush would release, and reading it changes nothing (word)")
    func bufferedCountWord() {
        var chunker = SpeechChunker(granularity: .word)
        #expect(chunker.accept("Look at the").map(\.text) == ["Look", "at"])
        let held = chunker.bufferedCount
        #expect(held == 3)
        #expect(chunker.bufferedCount == held)
        #expect(chunker.flush()?.text.count == held)
    }
}

// MARK: - SpeechQueue onStarted

/// A streaming player that opens with its first sample at once and lets the test fire each chunk's own start,
/// as PocketTTS's ledger does.
actor StartReportingStreamingPlayer: ReplyStreamingUtterancePlaying {
    private(set) var texts: [String] = []
    /// Chunks that came through the `onPlayed`-only entry.
    private(set) var startless = 0
    private var starts: [@Sendable () -> Void] = []

    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        onStart()
        return true
    }
    func enqueueReply(_ chunk: SpeechChunk) async {
        Issue.record("the untagged enqueueReply was reached")
    }
    /// Reached only when the queue drops the start: the chunk is recorded with a start that does nothing.
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        texts.append(chunk.text)
        starts.append({})
        startless += 1
    }
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onStarted: @escaping @Sendable () -> Void,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        texts.append(chunk.text)
        starts.append(onStarted)
    }
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {}
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        Issue.record("streaming player unexpectedly received play(_:)")
    }
    func cancelCurrent() async {}

    func start(_ index: Int) { if starts.indices.contains(index) { starts[index]() } }
}

final class StartCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int: Int] = [:]
    func bump(_ index: Int) { lock.lock(); counts[index, default: 0] += 1; lock.unlock() }
    func count(_ index: Int) -> Int { lock.lock(); defer { lock.unlock() }; return counts[index] ?? 0 }
}

extension SpeechQueueTests {
    private static func chunk(_ text: String) -> SpeechChunk { SpeechChunk(text: text, isMidSentence: false) }

    @Test("onStarted fires once per streamed chunk; the opening chunk once although two signals reach it")
    func onStartedPerStreamedChunk() async {
        let player = StartReportingStreamingPlayer()
        let queue = SpeechQueue(player: player)
        let counts = StartCounts()
        await queue.enqueue(Self.chunk("One."), owner: nil, onStarted: { counts.bump(0) })
        await queue.enqueue(Self.chunk("Two."), owner: nil, onStarted: { counts.bump(1) })
        #expect(counts.count(0) == 1, "the session's own first sample is chunk 0's start")
        #expect(counts.count(1) == 0)

        await player.start(0)   // the player's per-chunk start for the same chunk
        await player.start(1)
        await player.start(1)
        #expect(counts.count(0) == 1)
        #expect(counts.count(1) == 1)
    }

    @Test("on the per-utterance path onStarted fires for every chunk")
    func onStartedOnDrainPath() async {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)
        let counts = StartCounts()
        await queue.enqueue(Self.chunk("One."), owner: nil, onStarted: { counts.bump(0) })
        await queue.enqueue(Self.chunk("Two."), owner: nil, onStarted: { counts.bump(1) })
        #expect(await waitUntil(2) { counts.count(0) == 1 })
        #expect(counts.count(1) == 0)
        await player.release()
        #expect(await waitUntil(2) { counts.count(1) == 1 })
        await player.release()
    }

    @Test("a player that keeps the protocol default gives later chunks no start")
    func defaultPlayerGivesNoLaterStarts() async {
        let player = TaggedStreamingPlayer()
        let queue = SpeechQueue(player: player)
        let counts = StartCounts()
        await queue.enqueue(Self.chunk("One."), owner: nil, onStarted: { counts.bump(0) })
        await queue.enqueue(Self.chunk("Two."), owner: nil, onStarted: { counts.bump(1) })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(counts.count(0) == 1)
        #expect(counts.count(1) == 0)
    }
}

// MARK: - Heard: a later part that started counts as cut

extension QueueSpeakerTests {
    @Test("a later part whose own start fired counts as cut when interrupted, not as not played")
    func laterStartedPartIsCut() async {
        let player = StartReportingStreamingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let speaking = await speaker.start(Utterance(parts: [
            SpeechChunk(text: "First.", isMidSentence: false),
            SpeechChunk(text: "Second.", isMidSentence: false),
            SpeechChunk(text: "Third.", isMidSentence: false),
        ]), as: .aside)
        await player.start(1)
        await speaker.interrupt()

        let heard = await speaking.heard()
        #expect(heard.chunks.map(\.playback) == [.cut, .cut, .notPlayed])
    }
}

// MARK: - UtteranceLedger.playedFrame

extension UtteranceLedgerTests {
    @Test("playedFrame names a text as started on its first played frame only; played(ordinal:) is unchanged")
    func playedFrameReportsStartOnce() throws {
        let first = UtteranceTag(id: 1, owner: nil, text: "One.")
        let second = UtteranceTag(id: 2, owner: nil, text: "Two.")
        var ledger = UtteranceLedger()
        ledger.enqueued(first)
        ledger.enqueued(second)
        for frame in 0..<2 { _ = ledger.generated(utteranceIndex: 0, chunkIndex: 0, chunkCount: 1, frameIndex: frame) }
        _ = ledger.generated(utteranceIndex: 1, chunkIndex: 0, chunkCount: 1, frameIndex: 0)

        let a = ledger.playedFrame(ordinal: 0)
        #expect(a.started == first)
        #expect(a.report == nil)
        let b = ledger.playedFrame(ordinal: 0)
        #expect(b.started == nil)
        #expect(b.report?.id == 1, "the second of two frames completes #1")
        let c = ledger.playedFrame(ordinal: 1)
        #expect(c.started == second)
        #expect(ledger.playedFrame(ordinal: 7).started == nil)

        // The wrapper reports exactly what it did before.
        var plain = UtteranceLedger()
        plain.enqueued(first)
        _ = plain.generated(utteranceIndex: 0, chunkIndex: 0, chunkCount: 1, frameIndex: 0)
        _ = plain.streamFinished()
        #expect(plain.played(ordinal: 0)?.isComplete == true)
    }
}

// MARK: - Bicycle: per-text starts

extension BicycleCloudSpeechSessionTests {

    static func silence(_ count: Int) -> Data { pcm16(Array(repeating: 0, count: count)) }

    @Test("25: a text has started once played seconds × rate reaches its character start")
    func startedTextCountAtBoundaries() {
        let starts = [0, 13, 28]
        #expect(BicycleCloudSpeechSession.startedTextCount(starts: starts, playedSeconds: 0, rate: 14) == 1)
        #expect(BicycleCloudSpeechSession.startedTextCount(starts: starts, playedSeconds: 12.99 / 14, rate: 14) == 1)
        #expect(BicycleCloudSpeechSession.startedTextCount(starts: starts, playedSeconds: 13.0 / 14, rate: 14) == 2)
        #expect(BicycleCloudSpeechSession.startedTextCount(starts: starts, playedSeconds: 2, rate: 14) == 3)
        #expect(BicycleCloudSpeechSession.startedTextCount(starts: [], playedSeconds: 2, rate: 14) == 0)
    }

    @Test("decode: response.started with exact sequence starts, sequence.started, and an unknown event")
    func decodeSequenceStarts() {
        let started = BicycleSpeechServerEvent.decode(
            #"{"type":"response.started","reply":4,"audio":{"encoding":"pcm_s16le","sample_rate":24000,"channels":1},"sequence_starts":"exact"}"#)
        #expect(started == .responseStarted(reply: 4, format: .expected, exactStarts: true))
        let plain = BicycleSpeechServerEvent.decode(
            #"{"type":"response.started","reply":4,"audio":{"encoding":"pcm_s16le","sample_rate":24000,"channels":1}}"#)
        #expect(plain == .responseStarted(reply: 4, format: .expected, exactStarts: false))
        #expect(BicycleSpeechServerEvent.decode(
            #"{"type":"sequence.started","reply":4,"sequence":2,"audio_offset_samples":51840}"#)
            == .sequenceStarted(reply: 4, sequence: 2, audioOffsetSamples: 51840))
        if case .other = BicycleSpeechServerEvent.decode(#"{"type":"word.timestamps","reply":4}"#) {} else {
            Issue.record("an unknown event must decode as .other")
        }
    }

    @Test("the incremental text starts match joinSent's")
    func textStartsMatchJoinSent() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())
        try await Self.beginFirstReply(session, opener)
        let texts = ["Hello ", "there", "world.", "  again"]
        for text in texts { await session.enqueue(SpeechChunk(text: text, isMidSentence: true)) }
        let spoken = texts.map { SpeechChunker.speakableText($0) }
        #expect(session.sentTextStarts == BicycleCloudSpeechSession.joinSent(spoken).starts)
    }

    @Test("exact mode: text 1 starts on the played buffer that reaches its sample offset, not before")
    func exactStartFiresAtItsOffset() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let first = Counter()
        let second = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        // "Hi." puts text 1 at character 4: the estimate would call it started at 4 ÷ 14 s = 6857 samples.
        await session.enqueue(SpeechChunk(text: "Hi.", isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: "Hi."),
                              onStarted: { first.bump() }, onPlayed: { _ in })
        await session.enqueue(SpeechChunk(text: "Next one.", isMidSentence: false),
                              tag: UtteranceTag(id: 2, owner: nil, text: "Next one."),
                              onStarted: { second.bump() }, onPlayed: { _ in })

        socket.pushEvent(#"{"type":"response.started","reply":1,"audio":{"encoding":"pcm_s16le","sample_rate":24000,"channels":1},"sequence_starts":"exact"}"#)
        socket.pushEvent(#"{"type":"sequence.started","reply":1,"sequence":0,"audio_offset_samples":0}"#)
        socket.push(.binary(Self.silence(7000)))
        socket.push(.binary(Self.silence(5000)))
        socket.pushEvent(#"{"type":"sequence.started","reply":1,"sequence":1,"audio_offset_samples":12000}"#)
        socket.push(.binary(Self.silence(1000)))
        try await Self.waitUntil("three buffers scheduled") { sink.scheduledSamples.count == 3 }

        sink.drainFirst(1)   // 7000 played: past the estimate, short of the offset
        #expect(first.value == 1)
        #expect(second.value == 0, "exact mode must not fire on the estimate")
        sink.drainFirst(1)   // 12000 played
        #expect(second.value == 1)
        sink.drainFirst(1)
        #expect(first.value == 1)
        #expect(second.value == 1)
    }

    @Test("without sequence starts the estimate fires a text's start from played time")
    func estimatedStartWithoutTheEvent() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let first = Counter()
        let second = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Hello there.", isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: "Hello there."),
                              onStarted: { first.bump() }, onPlayed: { _ in })
        await session.enqueue(SpeechChunk(text: "Next one.", isMidSentence: false),
                              tag: UtteranceTag(id: 2, owner: nil, text: "Next one."),
                              onStarted: { second.bump() }, onPlayed: { _ in })
        socket.pushResponseStarted(reply: 1)
        socket.pushEvent(#"{"type":"word.timestamps","reply":1}"#)
        socket.push(.binary(Self.silence(12_000)))
        socket.push(.binary(Self.silence(12_000)))
        try await Self.waitUntil("two buffers scheduled") { sink.scheduledSamples.count == 2 }

        sink.drainFirst(1)   // 0.5 s × 14 = 7 characters; text 1 starts at 13
        #expect(first.value == 1)
        #expect(second.value == 0)
        sink.drainFirst(1)   // 1.0 s × 14 = 14 characters
        #expect(second.value == 1)
    }

    @Test("cancel drops the starts a reply still holds")
    func cancelDropsPendingStarts() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let stale = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Hello there.", isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: "Hello there."),
                              onStarted: { stale.bump() }, onPlayed: { _ in })
        await session.cancel()

        #expect(await session.beginReply(voice: "diana", onStart: {}))
        let fresh = Counter()
        await session.enqueue(SpeechChunk(text: "New reply.", isMidSentence: false),
                              tag: UtteranceTag(id: 2, owner: nil, text: "New reply."),
                              onStarted: { fresh.bump() }, onPlayed: { _ in })
        socket.pushResponseStarted(reply: 2)
        socket.push(.binary(Self.silence(24_000)))
        try await Self.waitUntil("one buffer scheduled") { sink.scheduledSamples.count == 1 }
        sink.drain()
        #expect(fresh.value == 1)
        #expect(stale.value == 0)
    }
}
