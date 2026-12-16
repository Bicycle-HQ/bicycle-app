import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Perceive
@testable import Decide
@testable import Compose
@testable import Stage
@testable import Work
@testable import CanvasAssembly
@testable import TestSupport

/// A message typed into the transcript is a turn for the voice model.
@Suite("Typed turns go to the voice model")
struct TypedTurnTests {

    // MARK: - Doubles

    actor Router: VoiceTurnRouting {
        private var queue: [JevAnswers]
        private(set) var utterances: [String] = []
        init(_ queue: [JevAnswers]) { self.queue = queue }
        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            guard moment == .final else { return nil }
            utterances.append(input.utterance)
            return queue.isEmpty ? nil : queue.removeFirst()
        }
    }

    final class Dispatcher: VoiceDispatching, @unchecked Sendable {
        private let lock = NSLock()
        private var _briefs: [String] = []
        var briefs: [String] { lock.withLock { _briefs } }
        func dispatch(_ confirmed: ConfirmedBrief) async throws { lock.withLock { _briefs.append(confirmed.brief) } }
        func cancelBackgroundTask(named target: String) async throws {}
    }

    private struct Confirms: ConfirmationClassifying {
        func classify(brief: String, reply: String) async throws -> ConfirmationDecision { .confirm }
    }

    /// Reads every typed reply to a permission question as "allow".
    struct Allows: PermissionClassifying {
        func classify(question: String, reply: String) async throws -> PermissionReplyReading { .answer(.allow) }
    }

    final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var _answers: [(String, ConsentVoiceOutcome)] = []
        var answers: [(String, ConsentVoiceOutcome)] { lock.withLock { _answers } }
        func add(_ id: String, _ outcome: ConsentVoiceOutcome) { lock.withLock { _answers.append((id, outcome)) } }
    }

    actor Player: UtterancePlaying {
        private(set) var played: [String] = []
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            played.append(chunk.text)
            onStart()
        }
        func cancelCurrent() async {}
    }

    /// The ledger: what the history sink wrote, in order, as the factory's sink writes it with `recordTurn`.
    final class Ledger: @unchecked Sendable {
        private let lock = NSLock()
        private var _turns: [ConversationMessage] = []
        var turns: [ConversationMessage] { lock.withLock { _turns } }
        func record(_ role: ConversationMessage.Role, _ text: String) {
            lock.withLock { _turns.append(ConversationMessage(role: role, text: text)) }
        }
    }

    final class Counter: @unchecked Sendable { var value = 0 }

    static let scope = ConversationScope.board(id: UUID(), sessionID: "board-session")

    /// Jev's answers with `needs_work` at `session`: work from 0.70, an answer below 0.40.
    static func decision(session: Double) throws -> JevAnswers {
        JevAnswers(requestIntelligible: 0.95,
                   turnKind: .init(session >= 0.7 ? .doWork : .respond, confidence: 0.9),
                   taskSpecified: 0.9, needsWork: session)
    }

    /// The chain the factory builds, from the aggregator on.
    static func chain(sender: any VoiceStreaming, router: any VoiceTurnRouting,
                      dispatcher: any VoiceDispatching, history: ConversationHistoryStore,
                      speakerQueue: SpeechQueue, textOnly: Bool = false,
                      gate: ConfirmationGate? = nil) -> [any FrameProcessor] {
        let gate = gate ?? ConfirmationGate(classifier: Confirms(), policy: .agentDecides, timeoutSeconds: 0,
                                            history: history, sleep: { _ in })
        let replies = SpokenReplyHistory(store: history)
        return [
            UserContextAggregator(store: history, confirmationPending: { await gate.hasPendingQuestion }),
            VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                         context: { LLMProcessorTests.context() }, router: router, typed: textOnly),
            AssistantContextAggregator(replies: replies, confirmationPending: { await gate.hasPendingQuestion }),
            gate,
            DispatchSink(dispatcher: dispatcher, history: history),
        ] + (textOnly ? [TranscriptLineWriter(history: history)] : []) + [
            SpeechChunkerProcessor(),
            SpeakerSink(queue: speakerQueue, history: replies),
            OutcomeGate(),
        ]
    }

    static func history(_ ledger: Ledger, seed: [ConversationMessage] = []) -> ConversationHistoryStore {
        ConversationHistoryStore(ConversationHistory(messages: seed), sink: { role, text in ledger.record(role, text) })
    }

    /// A ledger kept in memory, read back the way the journal reads it: Canvas's turns as assistant messages,
    /// an agent's as context.
    final class MemoryLedger: ConversationLedger, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [(JournalEvent.Speaker, String)] = []
        var speakers: [JournalEvent.Speaker] { lock.withLock { rows.map(\.0) } }
        var texts: [String] { lock.withLock { rows.map(\.1) } }
        func clear() { lock.withLock { rows = [] } }
        func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {
            lock.withLock { rows.append((speaker, text)) }
        }
        func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}
        func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] {
            lock.withLock {
                rows.suffix(count).map { speaker, text in
                    ConversationMessage(role: speaker == .user ? .user : speaker == .canvas ? .assistant : .context,
                                        text: text)
                }
            }
        }
        func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] { try recentTurns(scope, count: .max) }
        func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? { nil }
        func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {}
        func unsummarisedTokens(_ scope: ConversationScope) throws -> Int { 0 }
    }

    /// Replays a fixture once released, so a test can hold a reply in flight.
    final class HoldingSender: VoiceStreaming, @unchecked Sendable {
        private let text: String
        private let lock = NSLock()
        private var released = false
        init(fixture: String) throws { text = try LLMProcessorTests.fixtureText(fixture) }
        func release() { lock.withLock { released = true } }
        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { continuation in
                Task {
                    while !self.lock.withLock({ self.released }) { try? await Task.sleep(nanoseconds: 10_000_000) }
                    for line in self.text.split(separator: "\n", omittingEmptySubsequences: false) {
                        continuation.yield(String(line))
                    }
                    continuation.finish()
                }
            }
        }
    }

    /// The text-only build `VoiceModel` hands `TypedTurns`, over the real resume path: history read from the
    /// ledger through the gate.
    static func textBuild(ledger: MemoryLedger, sender: any VoiceStreaming,
                          router: any VoiceTurnRouting = Router([]),
                          dispatcher: any VoiceDispatching = Dispatcher(),
                          builds: Counter? = nil, answers: Answers? = nil) -> TypedTurns.Build {
        { scope, gate in
            builds?.value += 1
            let gated = gate(ledger)
            let history = ConversationResume.read(ledger: gated, scope: scope).history(ledger: gated, scope: scope)
            let confirmation = ConfirmationGate(
                classifier: Confirms(), policy: .agentDecides, timeoutSeconds: 0,
                consentClassifier: Allows(),
                onConsentReply: { id, outcome in answers?.add(id, outcome); return .close },
                history: history,
                // Real time: a consent question waits up to a minute for its answer.
                sleep: { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) })
            let pipeline = await Pipeline(processors: Self.chain(
                sender: sender, router: router, dispatcher: dispatcher,
                history: history, speakerQueue: SpeechQueue(player: SilentUtterancePlayer()), textOnly: true, gate: confirmation))
            return TypedTurns.TextSession(pipeline: pipeline, history: history,
                                          hasPendingQuestion: { await confirmation.hasPendingQuestion })
        }
    }

    static func messages(_ request: URLRequest?) throws -> [String] {
        let body = try LLMProcessorTests.body(try #require(request))
        let messages = try #require(body["messages"] as? [[String: Any]])
        return messages.map { String(describing: $0["content"] ?? "") }
    }

    // MARK: - (a) idle: the voice model answers into the transcript

    @Test("(a) a typed hi with no live conversation is answered by the voice model, into the ledger, with no agent run")
    func typedHiIsAnsweredTextOnly() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = Router([try Self.decision(session: 0.05)])
        let dispatcher = Dispatcher()
        let ledger = MemoryLedger()
        let turns = await TypedTurns()
        let builds = Counter()

        let lane = try await turns.send("hi", scope: Self.scope, live: nil,
                                        source: .typed, build: Self.textBuild(ledger: ledger, sender: sender, router: router,
                                                              dispatcher: dispatcher, builds: builds))

        #expect(lane == .textOnly)
        #expect(builds.value == 1)
        #expect(await waitUntil(5) { ledger.texts.count == 2 })
        #expect(ledger.speakers == [.user, .canvas])
        #expect(ledger.texts.first == "hi")
        #expect(ledger.texts.last?.contains("OutcomeCoordinator correlates Stop events") == true)
        #expect(await router.utterances == ["hi"], "the turn router scored the typed words")
        #expect(dispatcher.briefs.isEmpty, "no agent run for a hi")
        #expect(sender.requests.count == 1)
        await turns.end()
    }

    // MARK: - (b) Jev scores background work: dispatch as for speech

    @Test("(b) typed text the router scores as background work is dispatched, as the same words spoken would be")
    func typedBackgroundWorkDispatches() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let dispatcher = Dispatcher()
        let turns = await TypedTurns()

        _ = try await turns.send("find why the upload test fails on CI", scope: Self.scope, live: nil,
                                 source: .typed, build: Self.textBuild(ledger: MemoryLedger(), sender: sender,
                                                       router: Router([try Self.decision(session: 0.9)]),
                                                       dispatcher: dispatcher))

        #expect(await waitUntil(5) { !dispatcher.briefs.isEmpty })
        #expect(dispatcher.briefs.first?.contains("find why the upload test fails on CI") == true)
        await turns.end()
    }

    // MARK: - (d) live: the typed turn enters the live pipeline and is spoken

    @Test("(d) during a live conversation on the board, a typed turn goes into it and the reply reaches the speaker")
    func typedTurnDuringLiveConversationIsSpoken() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let player = Player()
        let live = await Pipeline(processors: Self.chain(
            sender: sender, router: Router([try Self.decision(session: 0.05)]), dispatcher: Dispatcher(),
            history: Self.history(Ledger()), speakerQueue: SpeechQueue(player: player)))
        await live.start()
        let turns = await TypedTurns()
        let builds = Counter()

        let lane = try await turns.send("hi", scope: Self.scope, live: (Self.scope, live),
                                        source: .typed, build: Self.textBuild(ledger: MemoryLedger(), sender: sender, builds: builds))

        #expect(lane == .liveConversation)
        #expect(builds.value == 0, "no text-only pipeline while a conversation is live on this board")
        // Chunks are spoken one at a time, with identifiers split for speech.
        let heard = await waitUntil(5) {
            await player.played.joined(separator: " ").contains("correlates Stop")
        }
        let played = await player.played
        #expect(heard, "played: \(played)")
        await live.stop()
    }

    @Test("the text-only chain over the factory's own silent queue commits the reply to history")
    func textOnlyChainCommitsTheReply() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let history = ConversationHistoryStore()
        let pipeline = await Pipeline(processors: Self.chain(
            sender: sender, router: Router([try Self.decision(session: 0.05)]), dispatcher: Dispatcher(),
            history: history,
            speakerQueue: VoiceChain.speakerQueue(textOnly: true, shared: nil, player: Player()),
            textOnly: true))
        await pipeline.start()
        await pipeline.push(UserTurnFrame(text: "hi", context: nil, source: .typed))
        let committed = await waitUntil(5) {
            await history.messages.contains { $0.role == .assistant && $0.text.contains("correlates Stop") }
        }
        let rows = await history.messages.map(\.text)
        #expect(committed, "rows: \(rows)")
        #expect(await history.messages.map(\.role) == [.user, .assistant])
        await pipeline.stop()
    }

    // MARK: - The text-only chain

    @Test("the text-only chain has no microphone, VAD, interruption or ASR node, and never plays through the shared queue")
    func textOnlyChainHasNoAudio() async throws {
        let body: [(String, any FrameProcessor)] = [("userContext", PassThroughProcessor()),
                                                     ("speaker", PassThroughProcessor())]
        let audio = VoiceChain.AudioHead(microphone: PassThroughProcessor(), vad: PassThroughProcessor(),
                                         interruption: PassThroughProcessor(), asr: PassThroughProcessor(),
                                         anchor: PassThroughProcessor())
        #expect(VoiceChain.stages(audio: nil, body: body).map(\.0) == ["userContext", "speaker"])
        #expect(VoiceChain.stages(audio: audio, body: body).map(\.0)
                == ["microphone", "vad", "interruption", "asr", "anchor", "userContext", "speaker"])

        let sharedPlayer = Player()
        let shared = SpeechQueue(player: sharedPlayer)
        let spokenQueue = VoiceChain.speakerQueue(textOnly: false, shared: shared, player: Player())
        #expect(spokenQueue === shared, "a spoken conversation keeps the app's one queue")
        let textQueue = VoiceChain.speakerQueue(textOnly: true, shared: shared, player: sharedPlayer)
        #expect(textQueue !== shared)
        let rig = await ScriptedPipeline.make([SpeakerSink(queue: textQueue, history: nil), PassThroughProcessor()])
        await rig.push(TTSTextFrame(chunk: SpeechChunk(text: "Sending this to Claude.", isMidSentence: false)))
        await rig.push(LLMResponseEndFrame(stopReason: nil))
        #expect(await waitUntil(3) { await rig.types(at: 1).contains("TTSStoppedFrame") })
        #expect(await sharedPlayer.played.isEmpty, "nothing reached the shared player")
    }

    // MARK: - (e) one history for typed and spoken turns, through the resume path

    @Test("(e) typed-then-spoken and spoken-then-typed both resume from the ledger")
    func typedAndSpokenShareOneHistory() async throws {
        let ledger = MemoryLedger()
        let turns = await TypedTurns()
        _ = try await turns.send("hi", scope: Self.scope, live: nil, source: .typed, build: Self.textBuild(
            ledger: ledger, sender: try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"]),
            router: Router([try Self.decision(session: 0.05)])))
        #expect(await waitUntil(5) { ledger.texts.count == 2 })
        // Talk starts: the text-only pipeline ends, the conversation resumes from the ledger as
        // `VoicePipelineFactory.build` does.
        await turns.end()

        let spokenSender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let spokenHistory = ConversationResume.read(ledger: ledger, scope: Self.scope)
            .history(ledger: ledger, scope: Self.scope)
        let spoken = await Pipeline(processors: Self.chain(
            sender: spokenSender, router: Router([try Self.decision(session: 0.05)]), dispatcher: Dispatcher(),
            history: spokenHistory, speakerQueue: SpeechQueue(player: Player())))
        await spoken.start()
        await spoken.push(TranscriptionFrame(text: "and what else?"))
        #expect(await waitUntil(5) { ledger.texts.count == 4 })
        let spokenRequest = try Self.messages(spokenSender.requests.first)
        #expect(spokenRequest.first?.contains("hi") == true, "the typed turn opens the spoken turn's history")
        #expect(spokenRequest.contains { $0.contains("OutcomeCoordinator correlates Stop events") })
        #expect(spokenRequest.last?.contains("and what else?") == true)
        // Talk stops; the next typed turn builds fresh from the ledger.
        await spoken.stop()

        let typedSender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        _ = try await turns.send("one more", scope: Self.scope, live: nil, source: .typed, build: Self.textBuild(
            ledger: ledger, sender: typedSender, router: Router([try Self.decision(session: 0.05)])))
        #expect(await waitUntil(5) { !typedSender.requests.isEmpty })
        let typedRequest = try Self.messages(typedSender.requests.first)
        #expect(typedRequest.contains { $0.contains("and what else?") }, "the spoken turn is in the typed turn's history")
        #expect(typedRequest.last?.contains("one more") == true)
        await turns.end()
    }

    // MARK: - Canvas lines, routed by the lane of the work

    static func speakingQueue(_ queue: SpeechQueue) -> @Sendable () async -> Void {
        { await queue.enqueue(SpeechChunk(text: "spoken", isMidSentence: false)) }
    }

    @Test("a typed run's announcement and result go to the transcript, not the shared speech queue")
    func typedLaneLinesAreWrittenNotSpoken() async throws {
        let ledger = MemoryLedger()
        let turns = await TypedTurns()
        await turns.warm(scope: Self.scope, build: Self.textBuild(
            ledger: ledger, sender: try LLMProcessorTests.ScriptedSender(fixtures: [])))
        let sharedPlayer = Player()
        let shared = SpeechQueue(player: sharedPlayer)

        let announced = await turns.route("Sending this to Claude using Sonnet.", kind: .canvasLine, lane: .typed,
                                          scope: Self.scope, live: nil, ledger: ledger,
                                          speak: Self.speakingQueue(shared))
        let answered = await turns.route("[Task result] find the bug\nIt is in upload.swift.", kind: .agentResult,
                                         lane: .typed, scope: Self.scope, live: nil, ledger: ledger,
                                         speak: Self.speakingQueue(shared))
        #expect(announced && answered)
        #expect(ledger.speakers == [.canvas, .agent])
        #expect(ledger.texts.first == "Sending this to Claude using Sonnet.")
        let history = try #require(await turns.history(for: Self.scope))
        #expect(await history.messages.contains { $0.text.contains("It is in upload.swift.") },
                "the next typed turn can ask what it found")
        await shared.waitUntilIdle()
        #expect(await sharedPlayer.played.isEmpty)
        await turns.end()
    }

    /// Type "hi" on a board, press Talk there, ask by voice for a lookup, press Stop.
    @Test("a spoken lookup on a board typed on earlier is answered out loud, not in the transcript")
    func spokenRunAfterTypingIsSpoken() async throws {
        let ledger = MemoryLedger()
        let turns = await TypedTurns()
        _ = try await turns.send("hi", scope: Self.scope, live: nil, source: .typed, build: Self.textBuild(
            ledger: ledger, sender: try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"]),
            router: Router([try Self.decision(session: 0.05)])))
        #expect(await waitUntil(5) { ledger.texts.count == 2 })
        await turns.end()   // Talk starts on the board, and later stops.

        let sharedPlayer = Player()
        let shared = SpeechQueue(player: sharedPlayer)
        let written = await turns.route("[Task result] the spoken question\nIt is in upload.swift.",
                                        kind: .agentResult, lane: .spoken, scope: Self.scope, live: nil,
                                        ledger: ledger, speak: Self.speakingQueue(shared))
        await shared.waitUntilIdle()
        #expect(!written)
        #expect(await sharedPlayer.played == ["spoken"])
        #expect(ledger.texts.count == 2, "nothing was written for the spoken run")

        // A typed run whose answer lands after the text pipeline ended still goes to the transcript, straight
        // to the ledger.
        let typed = await turns.route("[Task result] the typed question", kind: .agentResult, lane: .typed,
                                      scope: Self.scope, live: nil, ledger: ledger,
                                      speak: Self.speakingQueue(shared))
        await shared.waitUntilIdle()
        #expect(typed)
        #expect(ledger.speakers.last == .agent)
        #expect(await sharedPlayer.played == ["spoken"], "the typed answer was not spoken")
    }

    @Test("a typed run's permission question is asked in the transcript and answered by typing; Talk ending it says so")
    func typedPermissionQuestionIsWritten() async throws {
        let ledger = MemoryLedger()
        let answers = Answers()
        let turns = await TypedTurns()
        await turns.warm(scope: Self.scope, build: Self.textBuild(
            ledger: ledger, sender: try LLMProcessorTests.ScriptedSender(fixtures: []), answers: answers))

        let question = "The agent on photos wants to run npm test. Allow it?"
        #expect(await turns.askConsent(question, consentID: "req-1", scope: Self.scope))
        #expect(await waitUntil(3) { ledger.texts.contains(question) }, "asked in the transcript: \(ledger.texts)")
        _ = try await turns.send("yes go ahead", scope: Self.scope, live: nil, source: .typed, build: Self.textBuild(
            ledger: ledger, sender: try LLMProcessorTests.ScriptedSender(fixtures: [])))
        #expect(await waitUntil(3) { answers.answers.first?.0 == "req-1" })
        #expect(answers.answers.first?.1 == .answered(.allow))

        // A second question held when Talk starts is not dropped silently.
        #expect(await turns.askConsent("Allow it to write files?", consentID: "req-2", scope: Self.scope))
        #expect(await waitUntil(3) { ledger.texts.contains("Allow it to write files?") })
        await turns.end(waitingForReplyUpTo: 0)
        #expect(ledger.texts.last == TypedTurns.droppedPendingLine)
        #expect(await !turns.askConsent("again?", consentID: "req-3", scope: Self.scope),
                "no text pipeline, so the caller writes it and the board answers")
    }

    // MARK: - Clear Board

    @Test("Clear Board discards the text-only pipeline: the ledger closes at once and the next typed turn has no prior history")
    func clearBoardDiscardsTheTextPipeline() async throws {
        let ledger = MemoryLedger()
        let turns = await TypedTurns()
        let builds = Counter()
        _ = try await turns.send("hi", scope: Self.scope, live: nil, source: .typed, build: Self.textBuild(
            ledger: ledger, sender: try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"]),
            router: Router([try Self.decision(session: 0.05)]), builds: builds))
        #expect(await waitUntil(5) { ledger.texts.count == 2 })

        // `SessionManager.clearBoard`: the conversation is ended, then the rows go.
        await turns.discard(sessionID: Self.scope.sessionID)
        ledger.clear()
        #expect(await turns.textScope == nil)

        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        _ = try await turns.send("again", scope: Self.scope, live: nil, source: .typed, build: Self.textBuild(
            ledger: ledger, sender: sender, router: Router([try Self.decision(session: 0.05)]), builds: builds))
        #expect(builds.value == 2)
        #expect(await waitUntil(5) { !sender.requests.isEmpty })
        let request = try Self.messages(sender.requests.first)
        #expect(request.count == 1, "only the new turn: \(request)")
        await turns.end()
    }

    // MARK: - Lifecycle

    @Test("ending waits for a typed reply in flight, and a build ended midway is stopped, not orphaned")
    func lifecycleKeepsRepliesAndStopsOrphans() async throws {
        let ledger = MemoryLedger()
        let turns = await TypedTurns()
        let sender = try HoldingSender(fixture: "anthropic-text")
        _ = try await turns.send("hi", scope: Self.scope, live: nil, source: .typed, build: Self.textBuild(
            ledger: ledger, sender: sender, router: Router([try Self.decision(session: 0.05)])))
        let ended = Counter()
        let ending = Task { await turns.end(); ended.value = 1 }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(ended.value == 0, "Talk waits for the typed reply")
        sender.release()
        await ending.value
        #expect(ledger.speakers == [.user, .canvas], "the reply was written before the pipeline stopped")

        // A build Talk ends while it is still running.
        final class GateBox: @unchecked Sendable { var gate: GatedConversationLedger? }
        let captured = GateBox()
        let slow: TypedTurns.Build = { scope, gate in
            captured.gate = gate(ledger)
            try? await Task.sleep(nanoseconds: 300_000_000)
            let history = ConversationHistoryStore()
            return TypedTurns.TextSession(pipeline: await Pipeline(processors: [PassThroughProcessor()]),
                                          history: history)
        }
        let sending = Task { try await turns.send("late", scope: Self.scope, live: nil, source: .typed, build: slow) }
        try await Task.sleep(nanoseconds: 50_000_000)
        await turns.end()
        await #expect(throws: CancellationError.self) { try await sending.value }
        #expect(captured.gate?.isOpen == false, "the orphaned pipeline's ledger is closed")
        #expect(await turns.textScope == nil)
    }
}
