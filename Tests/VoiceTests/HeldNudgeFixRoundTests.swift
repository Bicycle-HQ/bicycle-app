import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Stage
@testable import TestSupport

// A hold must never swallow another reply, a line Canvas owns or the next turn, and a hold must always end.
struct HeldNudgeFixRoundTests {

    // MARK: - Rig

    typealias Recorder = HeldNudgeTests.Recorder
    typealias SleepGate = HeldNudgeTests.SleepGate

    /// A streaming player whose finish callback either chains (every `finishReply` is told) or is replaced by
    /// the next `finishReply`, the way Bicycle's `markInputFinished` and PocketTTS's keep only the last.
    final class FixPlayer: ReplyStreamingUtterancePlaying, @unchecked Sendable {
        enum FinishMode { case chains, replaces }
        let mode: FinishMode
        let reportsDrained: Bool
        let rejectsAfterClose: Bool
        /// Keeps the played reports past a cancel, so a test can deliver one late, as a device callback that
        /// was already in flight does.
        let keepsReportsOnCancel: Bool
        private var inputClosed = false
        private var refused: [String] = []
        private let lock = NSLock()
        private var log: [String] = []
        private var opened = 0
        private var resetCount = 0
        private var reports: [(UtteranceTag, @Sendable (UtterancePlayback) -> Void)] = []
        private var finishers: [@Sendable () -> Void] = []
        private var drainers: [@Sendable () -> Void] = []

        init(mode: FinishMode = .chains, reportsDrained: Bool = false, rejectsAfterClose: Bool = false,
             keepsReportsOnCancel: Bool = false) {
            self.mode = mode
            self.reportsDrained = reportsDrained
            self.rejectsAfterClose = rejectsAfterClose
            self.keepsReportsOnCancel = keepsReportsOnCancel
        }

        /// Bicycle's answer to text after `input_text.end`: not said, and the reply terminated (every report
        /// cut, drained and finished told).
        private func refuse(_ text: String) -> Bool {
            let due = locked { () -> (cut: [(UtteranceTag, @Sendable (UtterancePlayback) -> Void)],
                                      callbacks: [@Sendable () -> Void])? in
                guard rejectsAfterClose, inputClosed else { return nil }
                refused.append(text)
                defer { reports.removeAll(); drainers.removeAll(); finishers.removeAll() }
                return (reports, drainers + finishers)
            }
            guard let due else { return false }
            for (tag, report) in due.cut { report(UtterancePlayback(tag: tag, outcome: .cut)) }
            for callback in due.callbacks { callback() }
            return true
        }

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            locked { opened += 1; inputClosed = false; log.append("open") }
            onStart()
            return true
        }
        func enqueueReply(_ chunk: SpeechChunk) async {
            guard !refuse(chunk.text) else { return }
            locked { log.append("say:" + chunk.text) }
        }
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            guard !refuse(chunk.text) else { onPlayed(UtterancePlayback(tag: tag, outcome: .cut)); return }
            locked { log.append("say:" + chunk.text); reports.append((tag, onPlayed)) }
        }
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onStarted: @escaping @Sendable () -> Void,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            guard !refuse(chunk.text) else { onPlayed(UtterancePlayback(tag: tag, outcome: .cut)); return }
            locked { log.append("say:" + chunk.text); reports.append((tag, onPlayed)) }
            onStarted()
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
            locked {
                inputClosed = true
                log.append("close")
                if mode == .replaces { finishers = [onPlaybackFinished] } else { finishers.append(onPlaybackFinished) }
            }
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                         onDrained: @escaping @Sendable () -> Void) async {
            guard reportsDrained else {
                await finishReply(onPlaybackFinished: { onDrained(); onPlaybackFinished() })
                return
            }
            locked {
                inputClosed = true
                log.append("close")
                if mode == .replaces {
                    finishers = [onPlaybackFinished]
                    drainers = [onDrained]
                } else {
                    finishers.append(onPlaybackFinished)
                    drainers.append(onDrained)
                }
            }
        }
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            Issue.record("streaming player unexpectedly received play(_:)")
        }
        func cancelCurrent() async {
            locked {
                log.append("cancel")
                if !keepsReportsOnCancel { reports.removeAll() }
                finishers.removeAll()
                drainers.removeAll()
            }
        }
        func resetReplyPlayback() { locked { resetCount += 1 } }

        /// The first `count` chunks still waiting report played through.
        func report(first count: Int, frames: Int = 10) {
            let due = locked { () -> [(UtteranceTag, @Sendable (UtterancePlayback) -> Void)] in
                let due = Array(reports.prefix(count))
                reports.removeFirst(min(count, reports.count))
                return due
            }
            for (tag, report) in due {
                report(UtterancePlayback(tag: tag, outcome: .complete, framesGenerated: frames, framesPlayed: frames))
            }
        }
        /// Every sample played: every chunk reports, the drained callbacks run.
        func drain(frames: Int = 10) {
            report(first: Int.max, frames: frames)
            let due = locked { () -> [@Sendable () -> Void] in defer { drainers.removeAll() }; return drainers }
            for callback in due { callback() }
        }
        /// The session closes (Bicycle's `reply.done`).
        func finish() {
            let due = locked { () -> [@Sendable () -> Void] in defer { finishers.removeAll() }; return finishers }
            for callback in due { callback() }
        }
        func playOut(frames: Int = 10) {
            drain(frames: frames)
            finish()
        }

        /// Text refused because it came after the session's input closed.
        var rejected: [String] { locked { refused } }
        var said: [String] { locked { log.compactMap { $0.hasPrefix("say:") ? String($0.dropFirst(4)) : nil } } }
        var sessions: Int { locked { opened } }
        var closes: Int { locked { log.filter { $0 == "close" }.count } }
        var resets: Int { locked { resetCount } }
    }

    struct Rig {
        let player: FixPlayer
        let recorder = Recorder()
        let gate = SleepGate()
        let queue: SpeechQueue
        let speaker: QueueSpeaker
        let sink: SpeakerSink
        let turn = UUID()
        let visual = PendingVisual()
        let store = ConversationHistoryStore()
        let replies: SpokenReplyHistory
        let assistant: AssistantContextAggregator

        init(_ player: FixPlayer = FixPlayer(), floorCeiling: Duration = .seconds(20)) {
            self.player = player
            queue = SpeechQueue(player: player)
            speaker = QueueSpeaker(queue: queue, floorCeiling: floorCeiling)
            let gate = gate
            let queue = queue
            replies = SpokenReplyHistory(store: store, interruptedSpeech: { await queue.takeLastInterruption() })
            sink = SpeakerSink(speaker: speaker, cueCharactersPerSecond: nil,
                               sleep: { await gate.sleep($0) },
                               history: replies)
            assistant = AssistantContextAggregator(replies: replies)
        }

        /// The sink's pushes, recorded.
        var push: Push {
            let recorder = recorder
            return Push { frame, direction in await recorder.record(frame, direction) }
        }

        func send(_ frame: any Frame) async { _ = await sink.process(frame, push: push) }
        /// A frame from the voice model: the aggregator sees it first, then (text aside, which the chunker
        /// turns into chunks) the sink.
        func model(_ frame: any Frame) async {
            _ = await assistant.process(frame, push: Push { _, _ in })
            if !(frame is LLMTextFrame) { await send(frame) }
        }
        func target() async { await send(HoldTargetFrame(turn: turn, visual: visual)) }
        func end() async { await model(LLMResponseEndFrame(stopReason: nil)) }
        var assistantRows: [String] {
            get async { await store.messages.filter { $0.role == .assistant }.map(\.text).filter { !$0.isEmpty } }
        }
    }

    static func text(_ text: String, owner: String? = nil) -> TTSTextFrame {
        TTSTextFrame(chunk: SpeechChunk(text: text, isMidSentence: false), owner: owner)
    }



    // MARK: - Item 1: the next reply, an owned line

    // MARK: - Item 2: a hold always ends


    /// The next reply after a hold still gets its own stop.
    static func nextReplyStops(_ rig: Rig, after stops: Int) async -> Bool {
        await rig.send(Self.text("Next."))
        await rig.end()
        rig.player.playOut()
        return await waitUntil(2) { await rig.recorder.stoppedUp.count == stops + 1 }
    }

    // MARK: - Item 3: the gist ends when its audio drains

    // MARK: - Item 4: a hold with nothing after it

    // MARK: - Item 6: one reply for the dropped lines

    // MARK: - The .replace path keeps the 2 Oct rule

    @Test("R: a reply replaced by a dispatch line is committed marked where hearing stopped")
    func replacedReplyHistoryMarked() async {
        let rig = Rig()
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "First part. Second part."))
        await rig.send(Self.text("First part."))
        await rig.send(Self.text("Second part."))
        rig.player.report(first: 1)
        _ = await waitUntil(2) { await rig.recorder.count(UtterancePlayedFrame.self, .upstream) == 1 }
        await rig.send(OutcomeFrame(outcome: .dispatched(brief: "b", spoken: "Sending an agent.", announces: .replace)))
        rig.player.playOut()
        #expect(await waitUntil(2) { await rig.recorder.stoppedUp.count == 1 })
        let rows = await rig.assistantRows
        #expect(rows.first == "First part. [not heard from here] Second part.", "\(rows)")
    }
}
