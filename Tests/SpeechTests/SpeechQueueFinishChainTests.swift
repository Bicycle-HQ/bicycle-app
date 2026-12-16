import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// Every caller that closes a streaming session is told when it finishes, whatever the player does with a
// second close; and a session whose audio has drained is over for the next chunk, which opens a session of
// its own.
struct SpeechQueueFinishChainTests {

    /// Keeps only the last finish callback, as Bicycle and PocketTTS do, and can report the drained moment
    /// apart from the finish.
    final class LastFinishPlayer: ReplyStreamingUtterancePlaying, @unchecked Sendable {
        private let lock = NSLock()
        private var finisher: (@Sendable () -> Void)?
        private var drainer: (@Sendable () -> Void)?
        private var opened = 0
        private var closed = 0
        private var texts: [String] = []

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            locked { opened += 1 }
            onStart()
            return true
        }
        func enqueueReply(_ chunk: SpeechChunk) async { locked { texts.append(chunk.text) } }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
            locked { closed += 1; finisher = onPlaybackFinished }
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                         onDrained: @escaping @Sendable () -> Void) async {
            locked { closed += 1; finisher = onPlaybackFinished; drainer = onDrained }
        }
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {}
        func cancelCurrent() async {}

        func drain() {
            lock.lock(); let callback = drainer; drainer = nil; lock.unlock()
            callback?()
        }
        func finish() {
            lock.lock(); let callback = finisher; finisher = nil; lock.unlock()
            callback?()
        }
        var sessions: Int { lock.lock(); defer { lock.unlock() }; return opened }
        var closes: Int { lock.lock(); defer { lock.unlock() }; return closed }
    }

    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test("2(iii): each close is told when its own session finishes; text after a close opens a new session")
    func secondCloseChains() async {
        let player = LastFinishPlayer()
        let queue = SpeechQueue(player: player)
        let first = Count()
        let second = Count()
        await queue.enqueue(SpeechChunk(text: "Gist sentence.", isMidSentence: false), owner: nil)
        await queue.finishReply(onPlaybackFinished: { first.bump() })
        await queue.enqueue(SpeechChunk(text: "The task finished.", isMidSentence: false), owner: nil)
        await queue.finishReply(onPlaybackFinished: { second.bump() })
        player.drain()
        #expect(await waitUntil(2) { first.count == 1 && player.sessions == 2 && player.closes == 2 },
                "first=\(first.count) sessions=\(player.sessions) closes=\(player.closes)")
        #expect(second.count == 0, "the second session has not finished")
        player.finish()
        #expect(await waitUntil(2) { second.count == 1 })
    }

    @Test("2(iii): a second close with nothing after the first joins it: both told, the player closed once")
    func bareSecondCloseJoins() async {
        let player = LastFinishPlayer()
        let queue = SpeechQueue(player: player)
        let first = Count()
        let second = Count()
        await queue.enqueue(SpeechChunk(text: "Gist sentence.", isMidSentence: false), owner: nil)
        await queue.finishReply(onPlaybackFinished: { first.bump() })
        await queue.finishReply(onPlaybackFinished: { second.bump() })
        player.drain()
        player.finish()
        #expect(await waitUntil(2) { first.count == 1 && second.count == 1 },
                "first=\(first.count) second=\(second.count)")
        #expect(player.closes == 1, "input is closed once per session")
    }

    @Test("3: the drained moment is reported before the finish, and the next chunk opens a new session")
    func drainedBeforeFinish() async {
        let player = LastFinishPlayer()
        let queue = SpeechQueue(player: player)
        let drained = Count()
        let finished = Count()
        await queue.enqueue(SpeechChunk(text: "Gist sentence.", isMidSentence: false), owner: nil)
        await queue.finishReply(onPlaybackFinished: { finished.bump() }, onDrained: { drained.bump() })
        player.drain()
        #expect(await waitUntil(2) { drained.count == 1 })
        #expect(finished.count == 0, "the session has not closed yet")

        await queue.enqueue(SpeechChunk(text: "Want to see it?", isMidSentence: false), owner: nil)
        #expect(player.sessions == 2, "a drained session takes no more text")
        #expect(await waitUntil(2) { finished.count == 1 }, "the drained session is over for the queue")
    }
}

extension BicycleCloudSpeechSessionTests {
    @Test("3: onDrained fires when every scheduled sample has played with input closed, before reply.done")
    func drainedBeforeReplyDone() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let drained = Counter()
        let finished = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Short phrase.", isMidSentence: false))
        socket.pushResponseStarted(reply: 1)
        Self.pushAudio(socket, buffers: 3, seconds: 0.5)
        try await Self.waitUntil("reply 1 audio") { sink.scheduledSamples.count == 3 }
        await session.finish(onPlaybackFinished: { finished.bump() }, onDrained: { drained.bump() })
        #expect(drained.value == 0, "audio is still scheduled")
        sink.drain()
        try await Self.waitUntil("the drained report") { drained.value == 1 }
        #expect(finished.value == 0, "reply.done has not come")
        socket.pushReplyDone(reply: 1)
        try await Self.waitUntil("the finish") { finished.value == 1 }
        #expect(drained.value == 1, "drained fires once")
    }
}
