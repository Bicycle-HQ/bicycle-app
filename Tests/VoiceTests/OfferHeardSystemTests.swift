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

/// These tests run the whole voice path: the voice node (Decide and Reply, with the reply guard), the cue
/// stage, the chunker, `SpeakerSink` over a real `SpeechQueue`, and a fake player for each audio route.
@Suite("Offer heard from the speaker's playback record, through the voice path")
struct OfferHeardSystemTests {

    // MARK: - Routes

    enum Route: String, CaseIterable, CustomTestStringConvertible, Sendable {
        /// Bicycle Cloud: one streaming session, one word per text, every report held until the reply's
        /// `reply.done`, which comes after the audio has drained.
        case bicycle
        /// PocketTTS: one streaming session, one sentence per text, each text reported as it finishes playing.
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

    // MARK: - Fake players

    /// A reply-streaming player (Bicycle Cloud or PocketTTS).
    final class StreamingPlayer: ReplyStreamingUtterancePlaying, @unchecked Sendable {
        struct Text {
            let tag: UtteranceTag
            let onStarted: (@Sendable () -> Void)?
            let onPlayed: @Sendable (UtterancePlayback) -> Void
            var reported = false
        }

        /// Bicycle holds every report until `reply.done`; PocketTTS reports each text as it plays out.
        let reportsAtReplyDone: Bool
        /// Whether a drain is certain: PocketTTS's always is (it is its finish); Bicycle's only when the
        /// server announces `reply.audio_complete`.
        let confirmsDrain: Bool
        private let lock = NSLock()
        private var texts: [Text] = []
        private var played = 0
        private var startedCount = 0
        private var onStart: (@Sendable () -> Void)?
        private var finished: (@Sendable () -> Void)?
        private var drainedCallback: (@Sendable () -> Void)?
        private var inputClosed = false

        init(reportsAtReplyDone: Bool, confirmsDrain: Bool = true) {
            self.reportsAtReplyDone = reportsAtReplyDone
            self.confirmsDrain = confirmsDrain
        }

        var lastDrainWasCertain: Bool { confirmsDrain }

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            locked {
                texts = []
                played = 0
                startedCount = 0
                self.onStart = onStart
                finished = nil
                drainedCallback = nil
                inputClosed = false
            }
            return true
        }
        func enqueueReply(_ chunk: SpeechChunk) async {}
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            locked { texts.append(Text(tag: tag, onStarted: nil, onPlayed: onPlayed)) }
        }
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag, onStarted: @escaping @Sendable () -> Void,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            locked { texts.append(Text(tag: tag, onStarted: onStarted, onPlayed: onPlayed)) }
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
            await finishReply(onPlaybackFinished: onPlaybackFinished, onDrained: {})
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                         onDrained: @escaping @Sendable () -> Void) async {
            locked {
                inputClosed = true
                finished = onPlaybackFinished
                drainedCallback = onDrained
            }
        }
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async { onStart() }

        /// Barge-in: every text not yet reported is reported cut, with the frames it played.
        func cancelCurrent() async {
            let due: [(Text, Int)] = locked {
                let due = texts.enumerated().filter { !$0.element.reported }.map { index, text -> (Text, Int) in
                    let frames: Int
                    if index < played { frames = 10 } else if index < startedCount { frames = 5 } else { frames = 0 }
                    return (text, frames)
                }
                texts = []
                played = 0
                startedCount = 0
                onStart = nil
                finished = nil
                drainedCallback = nil
                return due
            }
            for (text, frames) in due {
                text.onPlayed(UtterancePlayback(tag: text.tag, outcome: .cut, framesGenerated: 10,
                                                framesPlayed: frames, isEstimated: reportsAtReplyDone))
            }
        }

        // The test's controls.

        var spoken: [String] { locked { texts.map(\.tag.text) } }
        var isClosed: Bool { locked { inputClosed } }

        /// Texts `0 ..< end` play to their end.
        func play(until end: Int) {
            let (start, starts, reports) = locked { () -> ((@Sendable () -> Void)?, [@Sendable () -> Void],
                                                           [(Text, UtterancePlayback)]) in
                let start = onStart
                onStart = nil
                let upper = min(end, texts.count)
                let starts = texts[min(startedCount, upper) ..< upper].compactMap(\.onStarted)
                startedCount = max(startedCount, upper)
                var reports: [(Text, UtterancePlayback)] = []
                if !reportsAtReplyDone {
                    for index in played ..< upper where !texts[index].reported {
                        texts[index].reported = true
                        reports.append((texts[index], UtterancePlayback(tag: texts[index].tag, outcome: .complete,
                                                                        framesGenerated: 10, framesPlayed: 10)))
                    }
                }
                played = max(played, upper)
                return (start, starts, reports)
            }
            start?()
            for callback in starts { callback() }
            for (text, playback) in reports { text.onPlayed(playback) }
        }

        /// Text `index` starts playing and does not end.
        func start(_ index: Int) {
            let (start, callback) = locked { () -> ((@Sendable () -> Void)?, (@Sendable () -> Void)?) in
                let start = onStart
                onStart = nil
                guard index < texts.count, startedCount <= index else { return (start, nil) }
                startedCount = index + 1
                return (start, texts[index].onStarted)
            }
            start?()
            callback?()
        }

        /// Every sample has played.
        func drain() {
            play(until: Int.max)
            let (drained, finished) = locked { () -> ((@Sendable () -> Void)?, (@Sendable () -> Void)?) in
                let drained = drainedCallback
                drainedCallback = nil
                let finished = reportsAtReplyDone ? nil : self.finished
                if !reportsAtReplyDone { self.finished = nil }
                return (drained, finished)
            }
            drained?()
            finished?()
        }

        /// Bicycle's quiet window passes during a server stall: the player says the reply drained though
        /// texts are still to play.
        func drainEarly() {
            let drained = locked { () -> (@Sendable () -> Void)? in
                defer { drainedCallback = nil }
                return drainedCallback
            }
            drained?()
        }

        /// Bicycle's `reply.done`: every text reported complete, then the reply closed.
        func replyDone() {
            let (reports, finished) = locked { () -> ([(Text, UtterancePlayback)], (@Sendable () -> Void)?) in
                let reports = texts.filter { !$0.reported }.map {
                    ($0, UtterancePlayback(tag: $0.tag, outcome: .complete, framesGenerated: 10, framesPlayed: 10,
                                           isEstimated: true))
                }
                texts = []
                let finished = self.finished
                self.finished = nil
                return (reports, finished)
            }
            for (text, playback) in reports { text.onPlayed(playback) }
            finished?()
        }
    }

    /// The system voice: `play` returns when the utterance has played, or when it is cancelled.
    final class UtterancePlayer: UtterancePlaying, @unchecked Sendable {
        private let lock = NSLock()
        private var current: (text: String, onStart: @Sendable () -> Void,
                              done: CheckedContinuation<Void, Never>)?
        private(set) var said: [String] = []

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            await withCheckedContinuation { continuation in
                locked {
                    said.append(chunk.text)
                    current = (chunk.text, onStart, continuation)
                }
            }
        }
        func cancelCurrent() async {
            let done = locked { () -> CheckedContinuation<Void, Never>? in
                defer { current = nil }
                return current?.done
            }
            done?.resume()
        }

        var waiting: String? { locked { current?.text } }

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

    // MARK: - The rig

    actor MutableBoard: BoardStateProvider {
        var board: Decide.BoardState
        init(_ board: Decide.BoardState) { self.board = board }
        func boardState() async -> Decide.BoardState { board }
        func codeLook(for text: String) async -> Decide.CodeLook? { nil }
        func set(_ board: Decide.BoardState) { self.board = board }
    }

    /// Collects the lines the speech path writes (`SpeechTrace`), which go to attached tracers.
    final class SpeechLines: Tracer, @unchecked Sendable {
        let log = TraceLog()
        var isEnabled: Bool { true }
        func write(_ line: String) { log.accept(line) }
    }

    struct Rig {
        let route: Route
        let pipeline: ScriptedPipeline
        let node: VoiceTurnNode
        let trace: TraceLog
        let board: MutableBoard
        let streaming: StreamingPlayer?
        let utterances: UtterancePlayer?
        /// The conversation, as `SpokenReplyHistory` commits it.
        let store: ConversationHistoryStore
    }

    /// The voice node's index in the chain: the interruption stage is the head, as in the app, where it sits
    /// ahead of the voice model.
    static let llm = 1

    static func rig(_ route: Route, router: any VoiceTurnRouting, replies: [String],
                    board: Decide.BoardState = .empty, confirmsDrain: Bool = true) async -> Rig {
        let trace = TraceLog()
        let provider = MutableBoard(board)
        let sender = ToolMarkupTests.TextsSender(replies.map { ToolMarkupTests.textStream(Self.deltas($0)) })
        let node = VoiceTurnNode(
            sender: sender, credential: LLMProcessorTests.credential(),
            context: { TurnProgramWiringTests.turnContext() },
            router: router, boardState: provider, trace: { trace.accept($0) })
        let streaming: StreamingPlayer?
        let utterances: UtterancePlayer?
        let player: any UtterancePlaying
        switch route {
        case .bicycle:
            streaming = StreamingPlayer(reportsAtReplyDone: true, confirmsDrain: confirmsDrain)
            utterances = nil; player = streaming!
        case .pocket:
            streaming = StreamingPlayer(reportsAtReplyDone: false); utterances = nil; player = streaming!
        case .apple:
            streaming = nil; utterances = UtterancePlayer(); player = utterances!
        }
        let queue = SpeechQueue(player: player)
        let store = ConversationHistoryStore()
        // History reads what a cut took from the queue, as in the app.
        let history = SpokenReplyHistory(store: store,
                                         interruptedSpeech: { await queue.takeLastInterruption() },
                                         speechWasIdle: { await queue.takeLastInterruptFoundIdle() })
        let speaker = SpeakerSink(queue: queue, history: history)
        let interruption = InterruptionController()
        await VoiceChain.wireSpeechProbes(interruption, queue: queue, history: store)
        let chunker = SpeechChunkerProcessor(makeChunker: { route.chunker() })
        let pipeline = await ScriptedPipeline.make(
            [interruption, node, CueProcessor(), AssistantContextAggregator(replies: history), chunker, speaker,
             PassThroughProcessor()],
            names: ["interruption", "llm", "cue", "assistantContext", "chunker", "speaker", "tail"])
        return Rig(route: route, pipeline: pipeline, node: node, trace: trace, board: provider,
                   streaming: streaming, utterances: utterances, store: store)
    }

    /// The model's reply as it streams: a word at a time.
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

    /// The person talks over the speaker: the microphone hears a voice and the recogniser decodes words.
    static func speak(_ words: String, _ rig: Rig) async {
        await rig.pipeline.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        await rig.pipeline.push(InterimTranscriptionFrame(text: words))
    }

    /// The recogniser decodes words with the microphone quiet: Canvas's own reply, heard back off the speakers.
    static func echo(_ words: String, _ rig: Rig) async {
        await rig.pipeline.push(VoiceActivityFrame(probability: 0.05, isAboveThreshold: false))
        await rig.pipeline.push(InterimTranscriptionFrame(text: words))
    }

    /// How many interruptions the interruption stage has handled.
    static func interruptions(_ rig: Rig) async -> Int {
        await rig.pipeline.interruptionCounts()[0]
    }

    /// The last reply the history committed.
    static func committedReply(_ rig: Rig) async -> String? {
        await rig.store.messages.last { $0.role == .assistant }?.text
    }

    static func plans(_ frames: [any Frame]) -> [Decide.TurnPlan] {
        frames.compactMap { ($0 as? TurnPlanFrame)?.plan }
    }

    static func spoken(_ frames: [any Frame]) -> String {
        frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
    }

    /// Where the offer starts among the texts the player was given, once the whole reply has reached it.
    static func offerIndex(_ rig: Rig, offer: String) async -> Int? {
        guard let player = rig.streaming else { return nil }
        let first = String(offer.split(separator: " ").first ?? "")
        let last = String(offer.split(separator: " ").last ?? "")
        _ = await waitUntil(5) { player.spoken.contains { $0.contains(last) } && player.isClosed }
        return player.spoken.firstIndex { $0.hasPrefix(first) }
    }

    /// Plays the reply up to (not into) the offer's line.
    static func playUntilOffer(_ rig: Rig, offer: String) async {
        if let player = rig.streaming {
            guard let index = await Self.offerIndex(rig, offer: offer) else { return }
            player.play(until: index)
        } else if let player = rig.utterances {
            let first = String(offer.split(separator: " ").first ?? "")
            while await waitUntil(3, { player.waiting != nil }), let waiting = player.waiting,
                  !waiting.contains(first) {
                player.playOne()
            }
        }
        await rig.pipeline.settle()
    }

    /// Plays the whole reply.
    static func playAll(_ rig: Rig, offer: String, replyDone: Bool = true) async {
        if let player = rig.streaming {
            _ = await Self.offerIndex(rig, offer: offer)
            player.drain()
            await rig.pipeline.settle()
            if replyDone, rig.route == .bicycle { player.replyDone() }
        } else if let player = rig.utterances {
            let last = String(offer.split(separator: " ").last ?? "")
            while await waitUntil(3, { player.waiting != nil }), let waiting = player.waiting {
                player.playOne()
                if waiting.contains(last) { break }
            }
        }
        await rig.pipeline.settle()
    }

    // MARK: - Turns

    static let answer = "Paste reads the clipboard, checks the image size and drops anything too large."
    static let walkOffer = Decide.Line.walkFlowchart
    static var islandReply: String { answer + " " + walkOffer }

    static func walkRouter() -> DecideWiringTests.JevRouter {
        DecideWiringTests.JevRouter([
            DecideRulesTests.answers(kind: .respond, place: .island, size: 2, shape: .process),
            DecideRulesTests.answers(kind: .answerToOffer, accepts: 0.9),
        ])
    }

    /// The island answer that ends on the walk offer, then the board with the island shown on it.
    static func askProcess(_ rig: Rig) async -> [any Frame] {
        let frames = await Self.turn("how does paste handle images?", rig)
        await rig.board.set(DecideWiringTests.diagramBoard)
        return frames
    }

    static func sayYes(_ rig: Rig) async -> [any Frame] {
        await Self.turn("Yeah.", rig, after: [
            ConversationMessage(role: .user, text: "how does paste handle images?"),
            ConversationMessage(role: .assistant, text: Self.islandReply),
        ])
    }

    static func accepted(_ frames: [any Frame]) -> Bool {
        Self.plans(frames).contains { $0.answersOffer == .accept }
    }

    // MARK: - Scenarios

    @Test("the first turn ends on the walk offer, said as the reply's closing sentence")
    func firstTurnEndsOnTheWalkOffer() async throws {
        let rig = await Self.rig(.pocket, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        let frames = await Self.askProcess(rig)
        #expect(Self.plans(frames).last?.offer?.kind.traceName.hasPrefix("walk_flowchart") == true,
                "\(Self.plans(frames).map(\.traceLine))")
        #expect(Self.spoken(frames).trimmingCharacters(in: .whitespaces).hasSuffix(Self.walkOffer), "\(Self.spoken(frames))")
    }

    @Test("1: an answer and its closing offer play to the end; a yes accepts the offer", arguments: Route.allCases)
    func offerPlayedIsAccepted(_ route: Route) async throws {
        let rig = await Self.rig(route, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        _ = await Self.askProcess(rig)
        await Self.playAll(rig, offer: Self.walkOffer)
        let yes = await Self.sayYes(rig)
        #expect(Self.accepted(yes), "\(Self.plans(yes).map(\.traceLine)) \(rig.trace.lines.filter { $0.contains("held offer") })")
        #expect(rig.trace.lines.contains { $0.contains("held offer heard") && $0.contains("words=8/8") },
                "\(rig.trace.lines.filter { $0.contains("held offer") })")
    }

    @Test("2: a barge-in before the offer's line starts drops it; a yes is not an accept; history commits the reply cut",
          arguments: Route.allCases)
    func bargeInBeforeOfferDropsIt(_ route: Route) async throws {
        let rig = await Self.rig(route, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        _ = await Self.askProcess(rig)
        await Self.playUntilOffer(rig, offer: Self.walkOffer)
        let before = await Self.interruptions(rig)
        await Self.speak("hold on a second", rig)
        #expect(await Self.interruptions(rig) == before + 1, "the person's words over the reply are a barge-in")
        let committed = await Self.committedReply(rig) ?? ""
        #expect(committed.contains(SpokenReplyHistory.notHeardMarker), "\(committed)")
        let yes = await Self.sayYes(rig)
        #expect(!Self.accepted(yes), "\(Self.plans(yes).map(\.traceLine))")
        #expect(rig.trace.lines.contains { $0.contains("held offer dropped: it was not heard") },
                "\(rig.trace.lines.filter { $0.contains("held offer") })")
    }

    @Test("2b: the Mac's chain barges in on words that repeat the pending turn's own (the web-only late-words rule is not wired here)",
          arguments: Route.allCases)
    func macBargesInOnRepeatedPendingWords(_ route: Route) async throws {
        let rig = await Self.rig(route, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        // The person's turn is written and its reply not yet given: the pending route decides (nothing is playing).
        await rig.store.appendSpokenUser("how does paste handle images?")
        let before = await Self.interruptions(rig)
        await Self.speak("paste handle images", rig)
        #expect(await Self.interruptions(rig) == before + 1,
                "on the Mac, words over a pending reply barge in even when they repeat the turn's own")
    }

    @Test("2a: a barge-in once the offer's last sentence has started keeps it heard; a yes accepts it",
          arguments: Route.allCases)
    func bargeInDuringOfferLastSentenceKeepsIt(_ route: Route) async throws {
        let rig = await Self.rig(route, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        _ = await Self.askProcess(rig)
        await Self.playUntilOffer(rig, offer: Self.walkOffer)
        // The offer's first text starts playing; the person answers over it.
        if let player = rig.streaming, let index = await Self.offerIndex(rig, offer: Self.walkOffer) {
            player.start(index)
        } else if let player = rig.utterances {
            player.startOne()
        }
        await rig.pipeline.settle()
        let before = await Self.interruptions(rig)
        await Self.speak("yes please do", rig)
        #expect(await Self.interruptions(rig) == before + 1, "the words over the playing offer are a barge-in")
        let yes = await Self.sayYes(rig)
        #expect(Self.accepted(yes), "\(Self.plans(yes).map(\.traceLine)) \(rig.trace.lines.filter { $0.contains("held offer") })")
        #expect(rig.trace.lines.contains { $0.contains("held offer heard") },
                "\(rig.trace.lines.filter { $0.contains("held offer") })")
    }

    @Test("3: speech after the audio drained, before the route closed the reply, is a new turn; the offer stays heard",
          arguments: Route.allCases)
    func speechAfterDrainIsANewTurn(_ route: Route) async throws {
        let rig = await Self.rig(route, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        _ = await Self.askProcess(rig)
        await Self.playAll(rig, offer: Self.walkOffer, replyDone: false)
        let before = await Self.interruptions(rig)
        await Self.speak("yes walk me through it", rig)
        #expect(await Self.interruptions(rig) == before, "a heard reply is not barged in on")
        let yes = await Self.sayYes(rig)
        #expect(Self.accepted(yes), "\(Self.plans(yes).map(\.traceLine)) \(rig.trace.lines.filter { $0.contains("held offer") })")
    }

    @Test("3a: the reply's own echo, decoded after its audio drained, is not a barge-in")
    func echoAfterDrainIsNotABargeIn() async throws {
        let rig = await Self.rig(.bicycle, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        _ = await Self.askProcess(rig)
        await Self.playAll(rig, offer: Self.walkOffer, replyDone: false)
        let before = await Self.interruptions(rig)
        await Self.echo("walk you through the flowchart", rig)
        #expect(await Self.interruptions(rig) == before, "words with the microphone quiet over a heard reply")
        let yes = await Self.sayYes(rig)
        #expect(Self.accepted(yes), "\(Self.plans(yes).map(\.traceLine))")
    }

    @Test("3b: a reply heard to its end commits whole, even when an interruption reaches it before the route closes it",
          arguments: Route.allCases)
    func drainedReplyCommitsWhole(_ route: Route) async throws {
        let rig = await Self.rig(route, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        _ = await Self.askProcess(rig)
        await Self.playAll(rig, offer: Self.walkOffer, replyDone: false)
        await rig.pipeline.pipeline.interrupt(reason: .bargeIn)
        await rig.pipeline.settle()
        let committed = await Self.committedReply(rig) ?? ""
        #expect(committed.contains(Self.walkOffer), "\(committed)")
        #expect(!committed.contains(SpokenReplyHistory.notHeardMarker), "\(committed)")
    }

    @Test("3c: Bicycle's quiet window passing in a server stall is not the reply heard; the offer waits and a barge-in still cuts")
    func quietWindowDrainIsNotHeard() async throws {
        let rig = await Self.rig(.bicycle, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."],
                                 confirmsDrain: false)
        _ = await Self.askProcess(rig)
        let player = try #require(rig.streaming)
        let index = try #require(await Self.offerIndex(rig, offer: Self.walkOffer))
        player.play(until: 2)
        await rig.pipeline.settle()
        // No frame for the quiet window: the player says drained, unconfirmed.
        player.drainEarly()
        await rig.pipeline.settle()
        // Nothing is reported played: the records reaching the voice node are still none (Bicycle reports at
        // `reply.done`).
        let played = await rig.pipeline.frames(at: Self.llm).compactMap { $0 as? UtterancePlayedFrame }
        #expect(played.isEmpty, "\(played.map { ($0.playback.text, $0.playback.isComplete) })")
        // The frames resume; the person talks before the offer plays.
        player.play(until: index)
        await rig.pipeline.settle()
        let before = await Self.interruptions(rig)
        await Self.speak("hold on a second", rig)
        #expect(await Self.interruptions(rig) == before + 1, "the reply is still playing: a barge-in")
        let committed = await Self.committedReply(rig) ?? ""
        #expect(committed.contains(SpokenReplyHistory.notHeardMarker), "\(committed)")
        let yes = await Self.sayYes(rig)
        #expect(!Self.accepted(yes), "\(Self.plans(yes).map(\.traceLine))")
        #expect(rig.trace.lines.contains { $0.contains("held offer dropped: it was not heard") },
                "\(rig.trace.lines.filter { $0.contains("held offer") })")
    }

    @Test("4: an offer that is a whole reply of its own still works", arguments: Route.allCases)
    func wholeReplyOfferStillWorks(_ route: Route) async throws {
        let router = DecideWiringTests.JevRouter([
            DecideWiringTests.answers(.doWork, needsWork: 0.55),
            DecideWiringTests.answers(.answerToOffer, accepts: 0.9),
        ])
        let rig = await Self.rig(route, router: router, replies: ["Unused.", "Unused."])
        let first = await Self.turn("why does the paste guard drop images?", rig)
        #expect(Self.spoken(first) == Decide.Line.sendAgentOffer)
        await Self.playAll(rig, offer: Decide.Line.sendAgentOffer)
        let yes = await Self.turn("yes", rig, after: [
            ConversationMessage(role: .user, text: "why does the paste guard drop images?"),
            ConversationMessage(role: .assistant, text: Decide.Line.sendAgentOffer),
        ])
        let sent = yes.compactMap { $0 as? ToolCallFrame }.filter { $0.name == VoiceTool.sendToSession.name }
        #expect(sent.count == 1, "\(rig.trace.lines.filter { $0.contains("held offer") })")
    }

    @Test("5: a pipeline stop is logged as a stop, not as a barge-in", arguments: Route.allCases)
    func pipelineStopIsLabelledAStop(_ route: Route) async throws {
        let lines = SpeechLines()
        let attachment = Trace.add(lines)
        defer { Trace.remove(attachment) }
        let rig = await Self.rig(route, router: Self.walkRouter(), replies: [Self.islandReply, "Okay."])
        _ = await Self.askProcess(rig)
        await Self.playUntilOffer(rig, offer: Self.walkOffer)
        await rig.pipeline.pipeline.interrupt(reason: .stopped)
        await rig.pipeline.settle()
        #expect(lines.log.contains("INTERRUPTED reason=pipeline stop"),
                "\(lines.log.lines.filter { $0.contains("INTERRUPTED") })")
    }
}
