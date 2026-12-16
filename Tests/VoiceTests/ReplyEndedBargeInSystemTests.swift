import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import Stage
@testable import Perceive
@testable import TestSupport

/// A reply played to its end, then the person said "Yes." 1.6 s later and it was handled as a barge-in
/// (`bargeIn decide … armed=y queue=n playing=y`).
@Suite("A line said after the reply finished is a new turn, through the voice path")
struct ReplyEndedBargeInSystemTests {

    enum Route: String, CaseIterable, CustomTestStringConvertible, Sendable {
        /// Bicycle Cloud: one streaming session, one word per text; the session ends at `reply.done`, after
        /// the audio has drained.
        case bicycle
        /// PocketTTS: one streaming session, one sentence per text.
        case pocket
        /// The system voice: one utterance at a time.
        case apple
        var testDescription: String { rawValue }

        func chunker() -> SpeechChunker {
            switch self {
            case .bicycle:
                SpeechChunker(firstChunkCharacters: SpeechChunker.noEarlyCut, maximumCharacters: .max,
                              granularity: .word)
            case .pocket:
                SpeechChunker(firstChunkCharacters: SpeechChunker.noEarlyCut,
                              maximumCharacters: SpeechChunker.pocketOverflowCharacters)
            case .apple:
                SpeechChunker()
            }
        }
    }

    // MARK: - Fake edges

    /// A reply-streaming player.
    final class StreamingPlayer: ReplyStreamingUtterancePlaying, @unchecked Sendable {
        /// Bicycle reports at `reply.done`; PocketTTS as each text plays.
        let reportsAtReplyDone: Bool
        private let lock = NSLock()
        private var texts: [(tag: UtteranceTag, onPlayed: @Sendable (UtterancePlayback) -> Void, reported: Bool)] = []
        private var played = 0
        private var onStart: (@Sendable () -> Void)?
        private var finished: (@Sendable () -> Void)?
        private var drained: (@Sendable () -> Void)?
        private var inputClosed = false

        init(reportsAtReplyDone: Bool) { self.reportsAtReplyDone = reportsAtReplyDone }

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            locked {
                texts = []
                played = 0
                self.onStart = onStart
                finished = nil
                drained = nil
                inputClosed = false
            }
            return true
        }
        func enqueueReply(_ chunk: SpeechChunk) async {}
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            locked { texts.append((tag, onPlayed, false)) }
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
            await finishReply(onPlaybackFinished: onPlaybackFinished, onDrained: {})
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                         onDrained: @escaping @Sendable () -> Void) async {
            locked {
                inputClosed = true
                finished = onPlaybackFinished
                drained = onDrained
            }
        }
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async { onStart() }

        func cancelCurrent() async {
            let due = locked { () -> [(UtteranceTag, @Sendable (UtterancePlayback) -> Void)] in
                defer { texts = []; played = 0; onStart = nil; finished = nil; drained = nil }
                return texts.filter { !$0.reported }.map { ($0.tag, $0.onPlayed) }
            }
            for (tag, onPlayed) in due {
                onPlayed(UtterancePlayback(tag: tag, outcome: .cut, framesGenerated: 10, framesPlayed: 0,
                                           isEstimated: reportsAtReplyDone))
            }
        }

        var isClosed: Bool { locked { inputClosed } }
        var count: Int { locked { texts.count } }

        /// Texts `0 ..< end` play to their end.
        func play(until end: Int) {
            let (start, reports) = locked { () -> ((@Sendable () -> Void)?, [(UtteranceTag, @Sendable (UtterancePlayback) -> Void)]) in
                let start = onStart
                onStart = nil
                let upper = min(end, texts.count)
                var reports: [(UtteranceTag, @Sendable (UtterancePlayback) -> Void)] = []
                if !reportsAtReplyDone {
                    for index in played ..< max(played, upper) where !texts[index].reported {
                        texts[index].reported = true
                        reports.append((texts[index].tag, texts[index].onPlayed))
                    }
                }
                played = max(played, upper)
                return (start, reports)
            }
            start?()
            for (tag, onPlayed) in reports {
                onPlayed(UtterancePlayback(tag: tag, outcome: .complete, framesGenerated: 10, framesPlayed: 10))
            }
        }

        /// Every sample has played.
        func drain() {
            play(until: Int.max)
            let (drained, finished) = locked { () -> ((@Sendable () -> Void)?, (@Sendable () -> Void)?) in
                defer { self.drained = nil; if !reportsAtReplyDone { self.finished = nil } }
                return (self.drained, reportsAtReplyDone ? nil : self.finished)
            }
            drained?()
            finished?()
        }

        /// Bicycle's `reply.done`: every text reported, then the session ends.
        func replyDone() {
            let (reports, finished) = locked { () -> ([(UtteranceTag, @Sendable (UtterancePlayback) -> Void)], (@Sendable () -> Void)?) in
                let reports = texts.filter { !$0.reported }.map { ($0.tag, $0.onPlayed) }
                texts = []
                defer { self.finished = nil }
                return (reports, self.finished)
            }
            for (tag, onPlayed) in reports {
                onPlayed(UtterancePlayback(tag: tag, outcome: .complete, framesGenerated: 10, framesPlayed: 10,
                                           isEstimated: true))
            }
            finished?()
        }
    }

    /// The system voice: `play` returns when the utterance has played.
    final class UtterancePlayer: UtterancePlaying, @unchecked Sendable {
        private let lock = NSLock()
        private var current: (onStart: @Sendable () -> Void, done: CheckedContinuation<Void, Never>)?

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            await withCheckedContinuation { continuation in locked { current = (onStart, continuation) } }
        }
        func cancelCurrent() async {
            let done = locked { () -> CheckedContinuation<Void, Never>? in defer { current = nil }; return current?.done }
            done?.resume()
        }

        var isWaiting: Bool { locked { current != nil } }

        /// The utterance waiting starts playing and does not end.
        func startOne() {
            let start = locked { current?.onStart }
            start?()
        }

        /// The utterance waiting plays to its end.
        func playOne() {
            let next = locked { () -> (@Sendable () -> Void, CheckedContinuation<Void, Never>)? in
                defer { current = nil }
                return current.map { ($0.onStart, $0.done) }
            }
            next?.0()
            next?.1.resume()
        }
    }

    /// The recogniser, between the interruption stage and the voice node as in the app.
    actor Recogniser: FrameProcessor {
        private var busy = false
        private(set) var holdsStop = false

        func hold() { busy = true }
        func release() { busy = false }

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            if frame is TTSStoppedFrame, busy {
                holdsStop = true
                while busy, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
                holdsStop = false
            }
            return .pass
        }
    }

    // MARK: - The rig

    struct Rig {
        let route: Route
        let pipeline: ScriptedPipeline
        let recogniser: Recogniser
        let streaming: StreamingPlayer?
        let utterances: UtterancePlayer?
        let store: ConversationHistoryStore
    }

    static let interruptionIndex = 0
    static let llm = 2

    static let answer = "Virtual memory gives each program its own address space. Want to go deeper?"
    static let second = "Sure. Each address is split into a page number and an offset."

    static func rig(_ route: Route) async -> Rig {
        let router = DecideWiringTests.JevRouter([DecideRulesTests.answers(kind: .respond),
                                                  DecideRulesTests.answers(kind: .respond)])
        let sender = ToolMarkupTests.TextsSender([Self.answer, Self.second].map {
            ToolMarkupTests.textStream(Self.deltas($0))
        })
        let node = VoiceTurnNode(
            sender: sender, credential: LLMProcessorTests.credential(),
            context: { TurnProgramWiringTests.turnContext() },
            router: router, boardState: DecideWiringTests.FixedBoard(board: .empty))
        let streaming: StreamingPlayer?
        let utterances: UtterancePlayer?
        let player: any UtterancePlaying
        switch route {
        case .bicycle:
            streaming = StreamingPlayer(reportsAtReplyDone: true); utterances = nil; player = streaming!
        case .pocket:
            streaming = StreamingPlayer(reportsAtReplyDone: false); utterances = nil; player = streaming!
        case .apple:
            streaming = nil; utterances = UtterancePlayer(); player = utterances!
        }
        let queue = SpeechQueue(player: player)
        let store = ConversationHistoryStore()
        let history = SpokenReplyHistory(store: store,
                                         interruptedSpeech: { await queue.takeLastInterruption() },
                                         speechWasIdle: { await queue.takeLastInterruptFoundIdle() })
        let speaker = SpeakerSink(queue: queue, history: history)
        // The interruption stage's probes, wired as `VoicePipelineFactory` wires them.
        let interruption = InterruptionController()
        await interruption.setReplyPending { store.hasPendingSpokenReplyNow }
        await interruption.setSpeechPlaying { queue.isPlayingNow }
        await interruption.setReplyEnded { speaker.replyEndedNow }
        let recogniser = Recogniser()
        let chunker = SpeechChunkerProcessor(makeChunker: { route.chunker() })
        let pipeline = await ScriptedPipeline.make(
            [interruption, recogniser, node, CueProcessor(), AssistantContextAggregator(replies: history), chunker,
             speaker, PassThroughProcessor()],
            names: ["interruption", "asr", "llm", "cue", "assistantContext", "chunker", "speaker", "tail"])
        return Rig(route: route, pipeline: pipeline, recogniser: recogniser, streaming: streaming,
                   utterances: utterances, store: store)
    }

    static func deltas(_ text: String) -> [String] {
        var out: [String] = []
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            out.append(out.isEmpty ? String(word) : " " + word)
        }
        return out
    }

    static func ends(_ rig: Rig) async -> Int {
        await rig.pipeline.types(at: Self.llm + 1).filter { $0 == "LLMResponseEndFrame" || $0 == "OutcomeFrame" }.count
    }

    /// One turn, to the end of its reply's text.
    @discardableResult
    static func turn(_ utterance: String, _ rig: Rig, after: [ConversationMessage] = []) async -> [any Frame] {
        let before = await rig.pipeline.frames(at: Self.llm + 1).count
        let ended = await Self.ends(rig)
        await rig.store.appendSpokenUser(utterance)
        await rig.pipeline.push(LLMRequestFrame(
            messages: after + [ConversationMessage(role: .user, text: utterance)], userUtterance: utterance))
        _ = await waitUntil(8) { await Self.ends(rig) > ended }
        await rig.pipeline.settle()
        return Array(await rig.pipeline.frames(at: Self.llm + 1).dropFirst(before))
    }

    static func spoken(_ frames: [any Frame]) -> String {
        frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
    }

    /// The person talks: the microphone hears a voice and the recogniser decodes words.
    static func speak(_ words: String, _ rig: Rig) async {
        await rig.pipeline.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        await rig.pipeline.push(InterimTranscriptionFrame(text: words))
    }

    static func interruptions(_ rig: Rig) async -> Int {
        await rig.pipeline.interruptionCounts()[Self.interruptionIndex]
    }

    static func committedReply(_ rig: Rig) async -> String? {
        await rig.store.messages.last { $0.role == .assistant }?.text
    }

    /// The reply's input has reached the player and closed.
    static func replyQueued(_ rig: Rig) async {
        if let player = rig.streaming {
            _ = await waitUntil(5) { player.isClosed }
        } else if let player = rig.utterances {
            _ = await waitUntil(5) { player.isWaiting }
        }
    }

    /// The whole reply plays and its speech session ends.
    static func playAll(_ rig: Rig) async {
        await Self.replyQueued(rig)
        if let player = rig.streaming {
            player.drain()
            await rig.pipeline.settle()
            if rig.route == .bicycle { player.replyDone() }
        } else if let player = rig.utterances {
            while await waitUntil(0.5, { player.isWaiting }) { player.playOne() }
        }
        await rig.pipeline.settle()
    }

    /// Part of the reply plays; the rest is still to come.
    static func playPart(_ rig: Rig) async {
        await Self.replyQueued(rig)
        if let player = rig.streaming {
            player.play(until: 1)
        } else if let player = rig.utterances {
            player.startOne()
        }
        await rig.pipeline.settle()
    }

    // MARK: - Scenarios

    @Test("a line said after the reply's session ended, before its stop reached the interruption stage, is a new turn",
          arguments: Route.allCases)
    func lineAfterReplyEndedIsANewTurn(_ route: Route) async throws {
        let rig = await Self.rig(route)
        let first = await Self.turn("what is virtual memory?", rig)
        #expect(Self.spoken(first).contains("go deeper"), "\(Self.spoken(first))")

        // The recogniser is busy when the reply's stop comes upstream.
        await rig.recogniser.hold()
        await Self.playAll(rig)
        #expect(await waitUntil(3) { await rig.recogniser.holdsStop },
                "the reply's stop is on its way and has not reached the interruption stage")

        let before = await Self.interruptions(rig)
        await Self.speak("yes go deeper please", rig)
        #expect(await Self.interruptions(rig) == before, "a line after the reply finished is not a barge-in")

        await rig.recogniser.release()
        await rig.pipeline.settle()
        let committed = await Self.committedReply(rig) ?? ""
        #expect(committed.contains("go deeper"), "\(committed)")
        #expect(!committed.contains(SpokenReplyHistory.notHeardMarker), "the reply was heard whole: \(committed)")

        // The line is the next turn, and it gets its reply.
        let next = await Self.turn("yes go deeper please", rig, after: [
            ConversationMessage(role: .user, text: "what is virtual memory?"),
            ConversationMessage(role: .assistant, text: Self.answer),
        ])
        #expect(Self.spoken(next).contains("page number"), "\(Self.spoken(next))")
    }

    @Test("words over a reply that is still playing are still a barge-in", arguments: Route.allCases)
    func wordsOverPlayingReplyStillBargeIn(_ route: Route) async throws {
        let rig = await Self.rig(route)
        _ = await Self.turn("what is virtual memory?", rig)
        await Self.playPart(rig)
        let before = await Self.interruptions(rig)
        await Self.speak("hold on a second", rig)
        #expect(await Self.interruptions(rig) == before + 1, "the person's words over the reply are a barge-in")
    }
}
