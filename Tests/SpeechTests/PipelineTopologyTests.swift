import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Perceive
@testable import Decide
@testable import Compose
@testable import Stage
@testable import Work
@testable import CanvasAssembly
@testable import TestSupport

// These are the tests the seven parallel worktrees could not have written: every one of them asserts a
// property of the COMPOSITION, through the §3.2 order, and every one of them was green in each processor's
// own suite while being false in the assembled chain.

@Suite("pipeline topology")
struct PipelineTopologyTests {

    // MARK: - Doubles

    /// Records the `URLRequest`s a processor actually built, and replays one scripted SSE body for each.
    final class RecordingSender: VoiceStreaming, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private let body: String

        init(body: String) { self.body = body }

        var requests: [URLRequest] {
            lock.lock(); defer { lock.unlock() }
            return _requests
        }

        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            lock.lock(); _requests.append(request.urlRequest); lock.unlock()
            let text = body
            return AsyncThrowingStream { continuation in
                for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                    continuation.yield(String(line))
                }
                continuation.finish()
            }
        }

        /// The `messages` array of the last request built, decoded from the body the provider would actually
        /// have received.
        func lastMessages() throws -> [[String: Any]] {
            let request = try #require(requests.last, "no request was ever built")
            let data = try #require(request.httpBody, "the request carried no body")
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require(body["messages"] as? [[String: Any]])
        }
    }

    /// Opens a stream and never finishes it — a model still generating when the user talks over it, which is
    /// the shape barge-in exists for.
    final class HangingSender: VoiceStreaming, @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [AsyncThrowingStream<String, Error>.Continuation] = []

        var isStreaming: Bool {
            lock.lock(); defer { lock.unlock() }
            return !continuations.isEmpty
        }

        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { continuation in
                self.lock.lock()
                self.continuations.append(continuation)
                self.lock.unlock()
            }
        }
    }

    static func credential() -> VoiceCredential {
        VoiceCredential(kind: .anthropicAPIKey, token: "test-token")
    }

    static func context() -> VoiceContext.Assembled {
        VoiceContext.Assembled(prompt: "You are a test.", cacheablePrefixLength: 0, hasFacts: false)
    }

    /// A minimal Anthropic SSE reply: one text delta, then a stop.
    static let replyBody = """
    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"About four hundred kilobytes."}}

    event: message_stop
    data: {"type":"message_stop"}

    """

    /// A reply that calls `look_up`, in the SSE shape `Tests/Fixtures/sse/anthropic-tool.txt` captured — one
    /// sentence, then a `tool_use` block whose input arrives as `input_json_delta` chunks.
    static let lookUpBody = """
    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Let me find out."}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: content_block_start
    data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"send_to_session","input":{}}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"brief\\": \\"why does a look-up fork the parent?\\"}"}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":1}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}

    event: message_stop
    data: {"type":"message_stop"}

    """

    /// Every `ConfirmedBrief` that actually reached a dispatcher.
    final class RecordingDispatcher: VoiceDispatching, @unchecked Sendable {
        private let lock = NSLock()
        private var _confirmed: [ConfirmedBrief] = []
        var confirmed: [ConfirmedBrief] {
            lock.lock(); defer { lock.unlock() }
            return _confirmed
        }
        func dispatch(_ confirmed: ConfirmedBrief) async throws { record(confirmed) }

        /// Synchronous, for `FakeDispatcher`'s reason in `ConfirmationGateTests`: `NSLock` is unavailable
        /// from an async context, and the recorded briefs are read from outside the pipeline's actors.
        private func record(_ confirmed: ConfirmedBrief) {
            lock.lock(); _confirmed.append(confirmed); lock.unlock()
        }
    }

    /// Never consulted on the paths these tests drive — a brief the floor calls reversible is released
    /// without a question — but `ConfirmationGate` requires one, and a double that answered would hide a
    /// policy change.
    actor UnusedClassifier: ConfirmationClassifying {
        func classify(brief: String, reply: String) async throws -> ConfirmationDecision {
            Issue.record("the classifier must not be consulted on an unasked brief")
            return .cancel
        }
    }

    /// The §3.2 chain, minus only the two nodes that cannot exist without hardware (`MicrophoneSource`) or a
    /// live model (`VADProcessor`'s Silero classifier is injectable, but `AudioFrame` classification is not
    /// what any test here is about).
    static func chain(
        transcriber: any StreamingTranscribing = ScriptedTranscriber(),
        sender: any VoiceStreaming,
        store: ConversationHistoryStore = ConversationHistoryStore(),
        trace: TraceProcessor = TraceProcessor(clock: { 0 }),
        selection: @escaping @Sendable () -> AnchoredTurnProcessor.Selection? = { nil },
        dispatcher: any VoiceDispatching = RecordingDispatcher(),
        policy: DispatchPolicy = .confirmWrites,
        // Most topology tests exercise the immediate-dispatch policy.
        classifier: any ConfirmationClassifying = UnusedClassifier(),
        gateTrace: @escaping @Sendable (String) -> Void = { _ in },
        router: (any VoiceTurnRouting)? = nil,
        islandPresenter: DispatchSink.Presenter? = nil
    ) async -> ScriptedPipeline {
        let interruption = InterruptionController()
        let replies = SpokenReplyHistory(store: store)
        let gate = ConfirmationGate(classifier: classifier, policy: policy, trace: gateTrace)
        return await ScriptedPipeline.make(
            [
                PassThroughProcessor(),
                interruption,
                ASRProcessor(transcriber: transcriber),
                AnchoredTurnProcessor(selection: selection),
                // As the factory wires it: a reply to the gate's open question is the gate's to read, not a new turn.
                UserContextAggregator(store: store, confirmationPending: { await gate.hasPendingQuestion }),
                VoiceTurnNode(sender: sender, credential: credential(), context: { context() }, router: router),
                AssistantContextAggregator(replies: replies, confirmationPending: { await gate.hasPendingQuestion }),
                gate,
                DispatchSink(dispatcher: dispatcher, islandPresenter: islandPresenter),
                SpeechChunkerProcessor(),
                SpeakerSink(queue: SpeechQueue(player: RecordingPlayer()), history: replies),
                trace,
                OutcomeGate(),
            ],
            names: [
                "head", "interruption", "asr", "anchor", "userContext", "llm",
                "assistantContext", "confirmation", "dispatch",
                "chunker", "speaker", "trace", "outcomeGate",
            ]
        )
    }

    static let traceIndex = 11
    static let outcomeGateIndex = 12

    // MARK: - The trace-and-state tail is reachable at all

    /// The Critical this whole round is named for.
    @Test("TraceProcessor observes the real SpeakerSink's TTSStartedFrame through the assembled chain")
    func traceObservesTTSStartedInTheRealChain() async throws {
        let sender = RecordingSender(body: Self.replyBody)
        let trace = TraceProcessor(clock: { 0 })
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(confirmed: "how big is it"),
            sender: sender,
            trace: trace
        )

        // A whole turn, driven from its CAUSE — the VAD's turn boundary — not from any frame constructed by hand.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        // The condition, not a quiescence heuristic: wait for the very state this test exists to prove is reachable.
        _ = await waitUntil(5) {
            await sp.frames(at: Self.outcomeGateIndex)
                .compactMap { ($0 as? StateFrame)?.state }
                .contains(.speaking)
        }

        let traceSaw = await sp.types(at: Self.traceIndex)
        #expect(traceSaw.contains("TTSStartedFrame"),
                "the frame `.firstAudio` and StateFrame(.speaking) are both built on, got \(traceSaw)")

        // …and the marks and states that depend on it.
        let summary = await trace.currentSummary
        #expect(summary?.contains("eou→audio 0ms") == true,
                "`.firstAudio` must be marked from the frame that just arrived, got \(String(describing: summary))")

        let states = await sp.frames(at: Self.outcomeGateIndex).compactMap { ($0 as? StateFrame)?.state }
        #expect(states.contains(.speaking),
                "the UI stuck on `.thinking` after every successful turn because this state was never emitted, got \(states)")
    }

    @Test("the reply finishing returns the UI to listening through the assembled chain")
    func traceObservesTTSStoppedInTheRealChain() async throws {
        let sender = RecordingSender(body: Self.replyBody)
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(confirmed: "what changed"),
            sender: sender
        )

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        // Four states, not "contains(.listening)": the pipeline's own `StartFrame` already produced a
        // `.listening` before this turn began, so a `contains` wait is satisfied instantly and the assertions
        // below then read a half-finished turn.
        _ = await waitUntil(5) {
            await sp.frames(at: Self.outcomeGateIndex)
                .compactMap { ($0 as? StateFrame)?.state }
                .count >= 4
        }

        let states = await sp.frames(at: Self.outcomeGateIndex).compactMap { ($0 as? StateFrame)?.state }
        // Q11's own asserted sequence, which was unreachable in the shipped chain: the turn must come back to
        // `.listening`, not stop at `.speaking`.
        #expect(states.last == .listening, "got \(states)")
        #expect(states.contains(.thinking) && states.contains(.speaking), "got \(states)")
    }

    @Test("a VoiceActivityFrame crosses InterruptionController instead of terminating in it")
    func voiceActivityReachesTheTail() async throws {
        let sender = RecordingSender(body: Self.replyBody)
        let sp = await Self.chain(sender: sender)

        // Unarmed (nothing playing) and armed are both `.consumed` before this fix, so neither reached the
        // node §3.2 assigns the barge-in trace to.
        await sp.push(VoiceActivityFrame(probability: 0.05, isAboveThreshold: false))
        _ = await waitUntil(5) { await sp.types(at: Self.traceIndex).contains("VoiceActivityFrame") }

        let traceSaw = await sp.types(at: Self.traceIndex)
        #expect(traceSaw.contains("VoiceActivityFrame"),
                "acting on a frame is not a reason to stop forwarding it, got \(traceSaw)")
    }

    @Test("an ASR partial reaches the barge-in gate upstream and the live-text state downstream")
    func partialsTravelBothWays() async throws {
        let sender = RecordingSender(body: Self.replyBody)
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(partial: "no wait", confirmed: "no wait"),
            sender: sender
        )

        await sp.push(AudioFrame(audio: CapturedAudio(
            samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000)))
        _ = await waitUntil(5) {
            let atTrace = await sp.types(at: Self.traceIndex).contains("InterimTranscriptionFrame")
            let atHead = await sp.types(at: 0).contains("InterimTranscriptionFrame")
            return atTrace && atHead
        }

        // Downstream: `TraceProcessor` turns it into the UI's live text (M1).
        let traceSaw = await sp.types(at: Self.traceIndex)
        #expect(traceSaw.contains("InterimTranscriptionFrame"), "got \(traceSaw)")

        // Upstream: `InterruptionController` sits BEFORE the ASR, so a partial pushed only downstream travels
        // away from it and `BargeInGate.admit(partial:)` — the meaningful transcript gate — is unreachable in
        // the assembled chain (I5).
        let headSaw = await sp.types(at: 0)
        #expect(headSaw.contains("InterimTranscriptionFrame"),
                "the partial must travel upstream past the barge-in gate, got \(headSaw)")
    }

    // MARK: - Conversation history actually reaches the model

    /// `UserContextAggregator` filled `LLMRequestFrame.messages` with every prior turn; `LLMProcessor` read
    /// `messages.last(where: user)` and called the single-utterance overload, so the `messages:` overload had
    /// **no production caller at all** — its only call in the tree was a test that invoked
    /// `VoiceRequest.build` directly, which is why the defect survived a green suite.
    @Test("a second turn's request carries the whole conversation, not just the latest utterance")
    func historyReachesTheModel() async throws {
        let sender = RecordingSender(body: Self.replyBody)
        let store = ConversationHistoryStore()
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(confirmed: "what does the fact store do"),
            sender: sender,
            store: store
        )

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) { await store.messages.count >= 2 }

        // Turn two.
        await sp.push(TranscriptionFrame(text: "how big is it"))
        _ = await waitUntil(5) { sender.requests.count >= 2 }

        let messages = try sender.lastMessages()
        // `#require`, not `#expect`, and that distinction is not style.
        try #require(messages.count == 3,
                     "user, assistant, user — a follow-up with no antecedent for \"it\" is the defect C5 exists to remove, got \(messages.count)")
        #expect(messages.first?["role"] as? String == "user")
        #expect(messages.first?["content"] as? String == "what does the fact store do")
        #expect(messages[1]["role"] as? String == "assistant")
        #expect(messages[1]["content"] as? String == "About four hundred kilobytes.")
        #expect(messages[2]["content"] as? String == "how big is it")
    }

    // MARK: - OutcomeFrame exactly once per turn

    @Test("a completed turn produces exactly one OutcomeFrame at the tail")
    func oneOutcomePerCompletedTurn() async throws {
        let sender = RecordingSender(body: Self.replyBody)
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(confirmed: "what changed"),
            sender: sender
        )

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) { await sp.types(at: Self.outcomeGateIndex).contains("OutcomeFrame") }

        let outcomes = await sp.types(at: Self.outcomeGateIndex).filter { $0 == "OutcomeFrame" }
        #expect(outcomes.count == 1, "invariant I3, got \(outcomes.count)")
    }

    @Test("an LLM failure produces exactly one OutcomeFrame, and it is the failure")
    func oneOutcomePerFailedTurn() async throws {
        // A provider error mid-stream: `LLMProcessor` emits `LLMResponseEndFrame(stopReason: "error")` —
        // which the chunker needs in order to flush what it had — and then `.failed`.
        let errorBody = """
        event: error
        data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}

        """
        let sender = RecordingSender(body: errorBody)
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(confirmed: "what changed"),
            sender: sender
        )

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) { await sp.types(at: Self.outcomeGateIndex).contains("OutcomeFrame") }

        let outcomes = await sp.frames(at: Self.outcomeGateIndex).compactMap { ($0 as? OutcomeFrame)?.outcome }
        #expect(outcomes.count == 1, "invariant I3 in the over-firing direction, got \(outcomes)")
        guard case .failed = outcomes.first else {
            Issue.record("a turn the model failed must be reported as failed, got \(String(describing: outcomes.first))")
            return
        }
    }

    @Test("a dead transcriber reports one failure per turn, not one per audio chunk")
    func aDeadTranscriberDoesNotFloodTheTail() async throws {
        struct Dead: Error, LocalizedError {
            var errorDescription: String? { "the model died mid-decode" }
        }
        /// Throws on every `append`, the way a dead model session does.
        actor DeadTranscriber: StreamingTranscribing {
            func append(_ audio: CapturedAudio) async throws { throw Dead() }
            func volatileTranscript() async -> String { "" }
            func confirmTranscript() async throws -> String { throw Dead() }
            func reset() async {}
        }

        let sender = RecordingSender(body: Self.replyBody)
        let sp = await Self.chain(transcriber: DeadTranscriber(), sender: sender)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        // Twenty chunks — five seconds of a dead session at the production cadence.
        for _ in 0..<20 {
            await sp.push(AudioFrame(audio: CapturedAudio(
                samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000)))
        }

        _ = await waitUntil(5) { await sp.types(at: Self.outcomeGateIndex).contains("OutcomeFrame") }
        let outcomes = await sp.types(at: Self.outcomeGateIndex).filter { $0 == "OutcomeFrame" }
        #expect(outcomes.count == 1, "one turn, one failure (I1/I3), got \(outcomes.count)")
    }

    @Test("the gate admits the first outcome of a turn and refuses the rest, and reopens for a new turn")
    func outcomeGateIsExactlyOncePerTurn() async throws {
        let gate = OutcomeGate()
        let sp = await ScriptedPipeline.make(
            [PassThroughProcessor(), gate, PassThroughProcessor()],
            names: ["head", "gate", "tail"]
        )

        // Nothing has started: an outcome here belongs to no turn.
        await sp.push(OutcomeFrame(outcome: .idle))
        #expect(await sp.types(at: 2).filter { $0 == "OutcomeFrame" }.isEmpty)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(OutcomeFrame(outcome: .idle))
        await sp.push(OutcomeFrame(outcome: .abandoned(.bargeIn)))
        await sp.push(OutcomeFrame(outcome: .failed("late")))
        #expect(await sp.types(at: 2).filter { $0 == "OutcomeFrame" }.count == 1)

        // A new turn reopens the slot — the gate is per turn, not per pipeline.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(OutcomeFrame(outcome: .abandoned(.bargeIn)))
        #expect(await sp.types(at: 2).filter { $0 == "OutcomeFrame" }.count == 2)

        #expect(await gate.admitted == 2)
        #expect(await gate.suppressed == 3)
    }

    @Test("an interrupted turn's abandoned outcome still reaches the tail through the gate")
    func theGateDoesNotSwallowTheInterruptedTurnsOutcome() async throws {
        // The ordering hazard `OutcomeGate` has no `interrupted(push:)` override for: the node behind `Trace`
        // is reset FIRST (the engine forwards the system frame before calling its own processor's reset), and
        // `Trace.interrupted` — which pushes `.abandoned` — runs afterwards.
        let sender = HangingSender()
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(confirmed: "stop the build"),
            sender: sender
        )

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        // BOTH conditions, and the second is the one that matters: an interruption FLUSHES every node's
        // queue, so a turn boundary still in flight when the barge-in lands is destroyed rather than opened —
        // and the turn this test needs open would never have started.
        _ = await waitUntil(5) {
            let streaming = sender.isStreaming
            let turnOpen = await sp.types(at: Self.traceIndex).contains("UserStoppedSpeakingFrame")
            return streaming && turnOpen
        }

        await sp.pipeline.interrupt(reason: .bargeIn)
        _ = await waitUntil(5) { await sp.types(at: Self.outcomeGateIndex).contains("OutcomeFrame") }

        let outcomes = await sp.frames(at: Self.outcomeGateIndex).compactMap { ($0 as? OutcomeFrame)?.outcome }
        #expect(outcomes.count == 1, "got \(outcomes)")
        #expect(outcomes.first?.isAbandoned == true)
    }

    // MARK: - The stuck `.hearing`

    /// The Critical these two tests are named for, from a real run.
    @Test("a partial with no VAD-opened turn never strands the UI in hearing")
    func partialsWithNoOpenTurnDoNotEnterHearing() async {
        let sender = RecordingSender(body: Self.replyBody)
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(partial: "you want to do"),
            sender: sender
        )

        for _ in 0..<6 { await sp.push(Self.silentChunk()) }

        // The positive control.
        let partials = await sp.frames(at: Self.outcomeGateIndex)
            .compactMap { ($0 as? InterimTranscriptionFrame)?.text }
        #expect(partials.contains("you want to do"),
                "the partials this test is about never reached the tail")

        let states = await sp.frames(at: Self.outcomeGateIndex)
            .compactMap { ($0 as? StateFrame)?.state }
        #expect(!states.contains(where: Self.isHearing),
                "a partial with no turn behind it entered a state nothing can leave, got \(states)")
    }

    /// The same defect from the other end: the turn DID open, and then ended. +25274 was the last
    /// `UserStoppedSpeakingFrame` of that run, and every partial after it belonged to no turn at all —
    /// including the ones that walked the UI back out of `.thinking` and into `.hearing`.
    @Test("a partial arriving after the turn ended does not walk the UI back into hearing")
    func partialsAfterTurnEndDoNotReEnterHearing() async {
        let sender = RecordingSender(body: Self.replyBody)
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(
                partial: "you want to do",
                confirmed: "what does this project do"),
            sender: sender
        )

        await sp.push(UserStartedSpeakingFrame())
        await sp.push(Self.silentChunk())
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) {
            await sp.frames(at: Self.outcomeGateIndex)
                .compactMap { ($0 as? StateFrame)?.state }
                .contains(.thinking)
        }

        let before = await sp.frames(at: Self.outcomeGateIndex).count
        for _ in 0..<4 { await sp.push(Self.silentChunk()) }

        let after = await sp.frames(at: Self.outcomeGateIndex)
        #expect(after.count > before, "no frame crossed the tail after the turn ended")

        let statesAfterTurnEnd = after.dropFirst(before)
            .compactMap { ($0 as? StateFrame)?.state }
        #expect(!statesAfterTurnEnd.contains(where: Self.isHearing),
                "the turn was over; a partial put the UI back into hearing, got \(statesAfterTurnEnd)")
    }

    // MARK: -: the anchor survives the assembled chain

    /// The one claim the whole ticket rests on, asserted where it is actually at risk.
    @Test("a question spoken with a block selected reaches the dispatcher carrying that block")
    func theAnchorSurvivesToTheDispatcher() async throws {
        let dispatcher = RecordingDispatcher()
        let traces = TraceBox()
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(confirmed: "why does that happen?"),
            sender: RecordingSender(body: Self.lookUpBody),
            selection: {
                AnchoredTurnProcessor.Selection(islandID: "answer-1", blockID: "s2",
                                                text: "Each look-up forks the parent session.")
            },
            dispatcher: dispatcher,
            gateTrace: { traces.note($0) },
            router: WorkRouter()
        )

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) { dispatcher.confirmed.count == 1 }

        let confirmed = try #require(dispatcher.confirmed.first,
                                     "no brief reached the dispatcher at all")
        #expect(confirmed.subjectIslandID == "answer-1")
        #expect(confirmed.subjectBlockID == "s2")
        #expect(confirmed.originIslandID == "answer-1")
        #expect(traces.lines.contains { $0.contains("anchor: island=answer-1 block=s2 answered=lookup") },
                "got \(traces.lines)")
    }

    /// And the ordinary turn, spoken with nothing selected, which must carry nothing: that answer mints an
    /// island of its own, and a subject invented here would write it into a document nobody pointed at.
    @Test("the same question with nothing selected reaches the dispatcher carrying no subject")
    func anUnanchoredTurnReachesTheDispatcherWithNoSubject() async throws {
        let dispatcher = RecordingDispatcher()
        let traces = TraceBox()
        let sp = await Self.chain(
            transcriber: ScriptedTranscriber(confirmed: "why does that happen?"),
            sender: RecordingSender(body: Self.lookUpBody),
            dispatcher: dispatcher,
            gateTrace: { traces.note($0) },
            router: WorkRouter()
        )

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) { dispatcher.confirmed.count == 1 }

        let confirmed = try #require(dispatcher.confirmed.first,
                                     "no brief reached the dispatcher at all")
        #expect(confirmed.subjectIslandID == nil)
        #expect(confirmed.subjectBlockID == nil)
        #expect(!traces.lines.contains { $0.contains("anchor:") }, "got \(traces.lines)")
    }

    struct WorkRouter: VoiceTurnRouting {
        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            moment == .final ? JevAnswers(requestIntelligible: 0.95, turnKind: .init(.doWork, confidence: 0.9),
                                          taskSpecified: 0.9, needsWork: 0.9) : nil
        }
    }

    /// Every line the gate wrote, from any thread.
    final class TraceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] {
            lock.lock(); defer { lock.unlock() }
            return _lines
        }
        func note(_ line: String) {
            lock.lock(); _lines.append(line); lock.unlock()
        }
    }

    /// 10 ms of silence — the shape `MicrophoneSource` delivers and `VADProcessor` forwards whether or not
    /// anybody is speaking.
    static func silentChunk() -> AudioFrame {
        AudioFrame(audio: CapturedAudio(samples: [Float](repeating: 0, count: 160), sampleRate: 16_000))
    }

    static let isHearing: @Sendable (ConversationState) -> Bool = { state in
        if case .hearing = state { return true }
        return false
    }
}
