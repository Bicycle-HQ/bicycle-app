import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import TestSupport

// A reply that writes ⟨hold⟩ before its closing question is split there when the turn's visual piece is not
// on the board yet: the gist plays, the question waits for the piece (at most six seconds from the gist's
// end), then plays as its own reply.
struct HeldNudgeTests {

    // MARK: - Rig

    static let island = "answer-1"
    static let address = Address(surface: island, part: "f1")

    /// A streaming player that records what it was told and plays a session out only when the test says so.
    actor HoldPlayer: ReplyStreamingUtterancePlaying {
        private(set) var events: [String] = []
        private(set) var sessions = 0
        private var reports: [(UtteranceTag, @Sendable (UtterancePlayback) -> Void)] = []
        private var finishers: [@Sendable () -> Void] = []

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            sessions += 1
            events.append("open")
            onStart()
            return true
        }
        func enqueueReply(_ chunk: SpeechChunk) async {
            Issue.record("the untagged enqueueReply was reached")
        }
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            events.append("say:" + chunk.text)
            reports.append((tag, onPlayed))
        }
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onStarted: @escaping @Sendable () -> Void,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            events.append("say:" + chunk.text)
            reports.append((tag, onPlayed))
            onStarted()
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
            events.append("close")
            finishers.append(onPlaybackFinished)
        }
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            Issue.record("streaming player unexpectedly received play(_:)")
        }
        func cancelCurrent() async { events.append("cancel") }

        /// The open session plays to its end: each chunk reports complete with `frames` frames, then the
        /// session's finish callback runs.
        func playOut(frames: Int = 10) {
            for (tag, report) in reports {
                report(UtterancePlayback(tag: tag, outcome: .complete, framesGenerated: frames, framesPlayed: frames))
            }
            reports.removeAll()
            let done = finishers
            finishers.removeAll()
            for finish in done { finish() }
        }

        var said: [String] { events.compactMap { $0.hasPrefix("say:") ? String($0.dropFirst(4)) : nil } }
        var closes: Int { events.filter { $0 == "close" }.count }
    }

    actor Recorder {
        private(set) var frames: [(frame: any Frame, direction: Direction)] = []
        func record(_ frame: any Frame, _ direction: Direction) { frames.append((frame, direction)) }
        func count<T>(_ type: T.Type, _ direction: Direction) -> Int {
            frames.filter { $0.frame is T && $0.direction == direction }.count
        }
        var stoppedUp: [TTSStoppedFrame] {
            frames.compactMap { $0.direction == .upstream ? $0.frame as? TTSStoppedFrame : nil }
        }
        var total: Int { frames.count }
    }

    final class Fired: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Address] = []
        func add(_ address: Address) { lock.lock(); items.append(address); lock.unlock() }
        var all: [Address] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// A `sleep` that returns only when the test opens it.
    final class SleepGate: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [Duration] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        var durations: [Duration] { lock.lock(); defer { lock.unlock() }; return asked }
        func sleep(_ duration: Duration) async {
            await withCheckedContinuation { continuation in
                lock.lock()
                asked.append(duration)
                if isOpen { lock.unlock(); continuation.resume(); return }
                waiting.append(continuation)
                lock.unlock()
            }
        }
        func open() {
            lock.lock()
            isOpen = true
            let resumed = waiting
            waiting.removeAll()
            lock.unlock()
            for continuation in resumed { continuation.resume() }
        }
    }

    struct Rig {
        let player = HoldPlayer()
        let recorder = Recorder()
        let fired = Fired()
        let gate = SleepGate()
        let speaker: QueueSpeaker
        let sink: SpeakerSink
        let turn = UUID()
        let visual = PendingVisual()

        init() {
            speaker = QueueSpeaker(queue: SpeechQueue(player: player))
            let fired = fired
            let gate = gate
            sink = SpeakerSink(speaker: speaker, fireCue: { fired.add($0) }, cueCharactersPerSecond: nil,
                               sleep: { await gate.sleep($0) },
                               history: nil)
        }

        var push: Push { let recorder = recorder; return Push { frame, direction in await recorder.record(frame, direction) } }

        func send(_ frame: any Frame) async { _ = await sink.process(frame, push: push) }
        func target() async { await send(HoldTargetFrame(turn: turn, visual: visual)) }
        func end() async { await send(LLMResponseEndFrame(stopReason: nil)) }
    }

    static func text(_ text: String, _ cues: [Cue] = []) -> TTSTextFrame {
        TTSTextFrame(chunk: SpeechChunk(text: text, isMidSentence: false), cues: cues)
    }
    static let nudge = text("Want to see it?", [Cue(offset: 0, address: address)])


    // MARK: - 20, 21, 22

    // MARK: - No split

    // MARK: - Barge-in, streaming tail, dispatch line

    // MARK: - Chunker and pass-through

    @Test("N8: HoldTargetFrame passes the cue stage and the chunker")
    func holdTargetPassesThrough() async {
        let frame = HoldTargetFrame(turn: UUID(), visual: PendingVisual())
        let ignore = Push { _, _ in }
        #expect(await CueProcessor().process(frame, push: ignore) == .pass)
        #expect(await SpeechChunkerProcessor().process(frame, push: ignore) == .pass)
    }

    // MARK: - Ledger (pure)

    static func tag(_ text: String) -> UtteranceTag { UtteranceTag(id: 1, owner: nil, text: text) }

    // MARK: - Offers (pure)
}
