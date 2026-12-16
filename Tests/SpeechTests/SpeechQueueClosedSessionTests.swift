import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// Bicycle refuses text after `input_text.end` and ends the reply, so the queue never hands text to a session
// whose input it closed: the text waits for that session to drain and opens the next one, and a close that
// follows it closes that next session.
struct SpeechQueueClosedSessionTests {

    /// Records, per session, what it was given, and keeps one finish and one drain callback per session, as
    /// Bicycle does.
    final class SessionPlayer: ReplyStreamingUtterancePlaying, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var closed = false
        private var late: [String] = []
        private var finisher: (@Sendable () -> Void)?
        private var drainer: (@Sendable () -> Void)?

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            locked { log.append("open"); closed = false }
            onStart()
            return true
        }
        func enqueueReply(_ chunk: SpeechChunk) async {
            locked {
                if closed { late.append(chunk.text) }
                log.append("say:" + chunk.text)
            }
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
            locked { closed = true; log.append("close"); finisher = onPlaybackFinished }
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                         onDrained: @escaping @Sendable () -> Void) async {
            locked { closed = true; log.append("close"); finisher = onPlaybackFinished; drainer = onDrained }
        }
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {}
        func cancelCurrent() async { locked { log.append("cancel"); finisher = nil; drainer = nil } }

        func drain() {
            let callback = locked { () -> (@Sendable () -> Void)? in defer { drainer = nil }; return drainer }
            callback?()
        }
        func finish() {
            let callback = locked { () -> (@Sendable () -> Void)? in defer { finisher = nil }; return finisher }
            callback?()
        }
        var events: [String] { locked { log } }
        var textAfterClose: [String] { locked { late } }
        var sessions: Int { locked { log.filter { $0 == "open" }.count } }
    }

    typealias Count = SpeechQueueFinishChainTests.Count

    final class Ends: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SpeechQueue.ChunkEnd] = []
        func add(_ end: SpeechQueue.ChunkEnd) { lock.lock(); items.append(end); lock.unlock() }
        var all: [SpeechQueue.ChunkEnd] { lock.lock(); defer { lock.unlock() }; return items }
    }

    static func chunk(_ text: String) -> SpeechChunk { SpeechChunk(text: text, isMidSentence: false) }

    @Test("1: text after a close waits for the drain, then opens a session of its own that its close closes")
    func textAfterCloseWaitsForDrain() async {
        let player = SessionPlayer()
        let queue = SpeechQueue(player: player)
        let first = Count()
        let second = Count()
        await queue.enqueue(Self.chunk("Gist sentence."), owner: nil)
        await queue.finishReply(onPlaybackFinished: { first.bump() }, onDrained: {})
        await queue.enqueue(Self.chunk("Next answer."), owner: nil)
        await queue.finishReply(onPlaybackFinished: { second.bump() })
        #expect(player.textAfterClose.isEmpty, "text went into a closed session: \(player.textAfterClose)")
        #expect(player.events == ["open", "say:Gist sentence.", "close"], "\(player.events)")

        player.drain()
        #expect(await waitUntil(2) {
            player.events == ["open", "say:Gist sentence.", "close", "open", "say:Next answer.", "close"]
        }, "\(player.events)")
        #expect(await waitUntil(2) { first.count == 1 }, "the drained session is over for its closer")
        #expect(second.count == 0, "the second close belongs to the second session")
        player.finish()
        #expect(await waitUntil(2) { second.count == 1 })
        #expect(first.count == 1)
    }

    @Test("1: text after a close also waits for a session that finishes without a separate drain")
    func textAfterCloseWaitsForFinish() async {
        let player = SessionPlayer()
        let queue = SpeechQueue(player: player)
        await queue.enqueue(Self.chunk("Gist sentence."), owner: nil)
        await queue.finishReply()
        await queue.enqueue(Self.chunk("Next answer."), owner: nil)
        #expect(player.textAfterClose.isEmpty, "\(player.textAfterClose)")
        player.finish()
        #expect(await waitUntil(2) { player.events.suffix(2) == ["open", "say:Next answer."] }, "\(player.events)")
        #expect(player.textAfterClose.isEmpty)
    }

    @Test("1: an interruption drops text waiting for a closed session, and reports it dropped")
    func interruptDropsWaitingText() async {
        let player = SessionPlayer()
        let queue = SpeechQueue(player: player)
        let ends = Ends()
        await queue.enqueue(Self.chunk("Gist sentence."), owner: nil)
        await queue.finishReply()
        await queue.enqueue(Self.chunk("Next answer."), owner: nil, onEnded: { ends.add($0) })
        await queue.interrupt()
        #expect(ends.all == [.dropped], "\(ends.all)")
        player.finish()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(player.sessions == 1, "\(player.events)")
        #expect(!(await queue.isPlaying))
    }
}
