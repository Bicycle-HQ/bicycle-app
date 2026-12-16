import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import TestSupport

/// F3b: a turn anchored to an island block is answered on that island.
struct TurnPathRound2Tests {

    // MARK: - Doubles

    /// Answers each final call with the next answers in its queue, and the moment calls with what it was given.
    actor MomentRouter: VoiceTurnRouting {
        private var turns: [JevAnswers?]
        let pause: JevAnswers?
        let boardMemory: Double?
        private(set) var turnInputs: [VoiceTurnRoutingInput] = []
        private(set) var pauseInputs: [VoiceTurnRoutingInput] = []
        private(set) var earlyInputs: [VoiceTurnRoutingInput] = []

        init(turns: [JevAnswers?], pause: JevAnswers? = JevAnswers(), boardMemory: Double? = nil) {
            self.turns = turns
            self.pause = pause
            self.boardMemory = boardMemory
        }

        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            switch moment {
            case .final:
                turnInputs.append(input)
                return turns.isEmpty ? nil : turns.removeFirst()
            case .pause:
                pauseInputs.append(input)
                return pause
            case .early:
                earlyInputs.append(input)
                return boardMemory.map { JevAnswers(needsBoardMemory: $0) }
            case .post, .explain:
                return nil
            }
        }
    }

    static func decision(_ answers: [String: Any]) -> JevAnswers {
        JevAnswers(answers: answers)
    }

    static func respond(size: Double = 0) -> JevAnswers {
        decision(TurnProgramWiringTests.answers(kind: "respond", size: size))
    }

    static func llm(sender: any VoiceStreaming, router: any VoiceTurnRouting, speculativeJev: Bool = false,
                    retriever: (any BoardRetrieving)? = nil, speculativeRetrieval: Bool = false,
                    band: UnsureBandChoice = .answer, trace: TraceLog = TraceLog()) -> VoiceTurnNode {
        VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                     context: { BoardEvidenceTests.base() }, router: router, retriever: retriever,
                     speculativeRetrieval: speculativeRetrieval, speculativeJev: speculativeJev,
                     unsureBand: { band }, trace: { trace.accept($0) })
    }

    static func rig(_ llm: VoiceTurnNode) async -> ScriptedPipeline {
        await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
    }

    static func ends(_ rig: ScriptedPipeline) async -> Int {
        await rig.types(at: 1).filter { $0 == "LLMResponseEndFrame" }.count
    }

    /// Pushes one request and waits for its response end.
    static func turn(_ utterance: String, rig: ScriptedPipeline) async -> [any Frame] {
        let before = await Self.ends(rig)
        await rig.pipeline.push(LLMRequestFrame(messages: [ConversationMessage(role: .user, text: utterance)],
                                                userUtterance: utterance))
        _ = await waitUntil(5) { await Self.ends(rig) > before }
        await rig.settle()
        var seen = 0
        return await rig.frames(at: 1).filter { frame in
            defer { if frame is LLMResponseEndFrame { seen += 1 } }
            return seen >= before
        }
    }

    static func spoken(_ frames: [any Frame]) -> String {
        TurnProgramWiringTests.spoken(frames)
    }

    static func speech() -> VoiceActivityFrame { VoiceActivityFrame(probability: 0.9, isAboveThreshold: true) }
    static func silence() -> VoiceActivityFrame { VoiceActivityFrame(probability: 0.0, isAboveThreshold: false) }

    // MARK: - Coverage nudge: recall when the board's context does not cover the turn

    @Test("coverage insufficient: the voice states no specifics it does not have and may recall; complete: no such rule")
    func insufficientCoverageNudgesRecall() async throws {
        let nudge = "Only specific names, paths, numbers or quotes that are not in your context are off limits; "
            + "for those, say you don't know that detail yet, or call recall"
        for (coverage, nudged) in [("insufficient", true), ("complete", false)] {
            var answers = TurnProgramWiringTests.answers(kind: "respond")
            answers["context_coverage"] = ["choice": coverage, "confidence": 0.87]
            let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["It is the clipboard type."])])
            let router = MomentRouter(turns: [Self.decision(answers)])
            let retriever = NonBlockingRetrievalTests.RecordingRetriever([])
            let rig = await Self.rig(Self.llm(sender: sender, router: router, retriever: retriever))
            _ = await Self.turn("why does pasting an image into the board fail?", rig: rig)
            let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
            #expect(system.contains(nudge) == nudged, "coverage=\(coverage)")
            #expect(await retriever.retrieved.isEmpty, "Canvas runs no search of its own")
        }
    }

    // MARK: - F3b: an anchored turn amends its island

    @Test("a turn anchored to an island block is answered on that island, size 1 or not, and the request names it")
    func anchoredTurnTargetsItsIsland() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([
            "Yes, deleting the reject would let the image past the gate.",
        ])])
        let router = MomentRouter(turns: [Self.respond(size: 0)])
        let rig = await Self.rig(Self.llm(sender: sender, router: router))
        let utterance = "can we just remove the if case and will it start working?"
        await rig.pipeline.push(UserTurnFrame(text: utterance, context: "imageEdge text",
                                              originIslandID: "answer-a1a58aea", originBlockID: "imageEdge",
                                              source: .speech))
        let frames = await Self.turn(utterance, rig: rig)

        let shown = TurnProgramWiringTests.presentations(frames)
        #expect(shown.map(\.place) == [.island])
        #expect(shown.first?.anchorIslandID == "answer-a1a58aea")
        #expect(shown.first?.anchorBlockID == "imageEdge")
        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        #expect(system.contains(ReplyProcessor.islandPlanLines(first: ReplyProcessor.firstSentenceLine)))
    }

    @Test("an anchor seen for another utterance does not carry to the next plain turn")
    func anchorDoesNotLeak() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["It is ninety seconds."])])
        let router = MomentRouter(turns: [Self.respond(size: 0)])
        let rig = await Self.rig(Self.llm(sender: sender, router: router))
        await rig.pipeline.push(UserTurnFrame(text: "a reply the gate took", context: nil,
                                              originIslandID: "answer-1", originBlockID: "b1", source: .speech))
        let frames = await Self.turn("how long is the ring buffer?", rig: rig)
        #expect(TurnProgramWiringTests.presentations(frames).isEmpty)
    }

    // MARK: - The lookup line is its own line

    @Test("\"Let me look that up.\" ends its own sentence before the answer: v59 heard \"up.Right\"")
    func lookupLineIsSeparated() async throws {
        let retriever = RecallToolTests.RecordingRetriever([])
        let sender = ToolMarkupTests.TextsSender([
            RecallToolTests.toolStream(text: "", tool: "recall", json: #"{"query": "image paste"}"#),
            ToolMarkupTests.textStream(["Right, that is working as designed."]),
        ])
        let router = MomentRouter(turns: [Self.respond(size: 0)])
        let rig = await Self.rig(Self.llm(sender: sender, router: router, retriever: retriever))
        let frames = await Self.turn("how does paste work?", rig: rig)

        let spoken = Self.spoken(frames)
        #expect(spoken.contains(ReplyProcessor.recallLookupLine + " Right,"), "glued: \(spoken)")
        let line = try #require(frames.firstIndex {
            ($0 as? LLMTextFrame)?.delta.hasPrefix(ReplyProcessor.recallLookupLine) == true
        })
        #expect(frames.indices.contains(line + 1) && frames[line + 1] is LLMTextBlockEndFrame,
                "the line is its own block, so the chunker ends the sentence there")
    }

    @Test("a recall with no query runs no search, and Canvas does not say it is looking")
    func emptyRecallSaysNoLookupLine() async throws {
        let retriever = RecallToolTests.RecordingRetriever([])
        let sender = ToolMarkupTests.TextsSender([
            RecallToolTests.toolStream(text: "", tool: "recall", json: #"{"query": ""}"#),
            ToolMarkupTests.textStream(["It is ninety seconds."]),
        ])
        let router = MomentRouter(turns: [Self.respond(size: 0)])
        let rig = await Self.rig(Self.llm(sender: sender, router: router, retriever: retriever))
        let frames = await Self.turn("how long is the ring buffer?", rig: rig)
        #expect(!Self.spoken(frames).contains(ReplyProcessor.recallLookupLine))
    }

    // MARK: - Jev by moment

    /// Every partial with new words is sent, not only the first silence's.
    @Test("partials with new words each issue a speculative call")
    func partialsIssueCalls() async throws {
        let router = MomentRouter(turns: [])
        let llm = Self.llm(sender: ToolMarkupTests.TextsSender([]), router: router, speculativeJev: true)
        let rig = await Self.rig(llm)
        for partial in ["how long", "how long is the", "how long is the ring buffer"] {
            await rig.pipeline.push(InterimTranscriptionFrame(text: partial))
        }
        await rig.settle()
        await llm.speculativeJev?.settled()
        #expect(await waitUntil { await router.pauseInputs.count == 3 })
        #expect(await router.pauseInputs.map(\.utterance)
                == ["how long", "how long is the", "how long is the ring buffer"])
    }

    @Test("silence after speech asks nothing the partials already asked; more silence issues none")
    func pauseCallOnce() async throws {
        let router = MomentRouter(turns: [])
        let trace = TraceLog()
        let llm = Self.llm(sender: ToolMarkupTests.TextsSender([]), router: router, speculativeJev: true, trace: trace)
        let rig = await Self.rig(llm)
        await rig.pipeline.push(Self.speech())
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is"))
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is the ring buffer"))
        for _ in 0..<4 { await rig.pipeline.push(Self.silence()) }
        await rig.settle()
        // 0151be2a: each partial with new words was already asked.
        #expect(await waitUntil { await router.pauseInputs.count == 2 })
        await llm.speculativeJev?.settled()
        let inputs = await router.pauseInputs
        #expect(inputs.map(\.utterance) == ["how long is", "how long is the ring buffer"])
        #expect(inputs.first?.availableContext.isEmpty == false, "the pause call carries the full state")
    }

    @Test("the moments: early once at six content words, pause at each speech-to-silence turn with new words")
    func momentsTable() {
        var moments = SpeculativeMoments()
        #expect(moments.partial("can you help me understand") == [])
        let six = "can you help me understand how paste images clipboard classifier works today"
        #expect(BoardRetrievalPrefetch.contentWords(six).count >= SpeculativeMoments.earlyContentWords)
        #expect(moments.partial(six) == [.early(six)])
        #expect(moments.partial(six + " please") == [], "early is asked once per turn")
        #expect(moments.voiceActivity(aboveThreshold: false) == nil, "no speech heard yet in this run")
        #expect(moments.voiceActivity(aboveThreshold: true) == nil)
        #expect(moments.voiceActivity(aboveThreshold: false) == .pause(six + " please"))
        #expect(moments.voiceActivity(aboveThreshold: false) == nil)
        #expect(moments.partial(six + " please now") == [.pause(six + " please now")],
                "words that land during the pause update the pause call")
        moments.endTurn()
        #expect(moments.partial(six) == [.early(six)], "a new turn asks early again")
    }

    @Test("early: one board-memory call at six content words, with a small state, and a yes opens the search")
    func earlyCallOpensRetrieval() async throws {
        let router = MomentRouter(turns: [], boardMemory: 0.9)
        let retriever = SpeculativeRAGTests.FileRetriever()
        let llm = Self.llm(sender: ToolMarkupTests.TextsSender([]), router: router, speculativeJev: true,
                           retriever: retriever, speculativeRetrieval: true)
        let rig = await Self.rig(llm)
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how does copy pasting"))
        await rig.settle()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await router.earlyInputs.isEmpty, "under six content words")
        let partial = "how does copy pasting into the canvas work for images today"
        await rig.pipeline.push(InterimTranscriptionFrame(text: partial))
        await rig.pipeline.push(InterimTranscriptionFrame(text: partial + " exactly"))
        await rig.settle()
        #expect(await waitUntil { await retriever.retrieved.count >= 1 })
        let early = await router.earlyInputs
        #expect(early.map(\.utterance) == [partial])
        #expect(early.first?.availableContext.isEmpty == true, "utterance and recent turns only")
        // 0151be2a: the partials themselves are also sent as speculative calls.
        #expect(await router.pauseInputs.allSatisfy { $0.utterance.hasPrefix("how does copy pasting") })
    }

    @Test("the pause call asks board memory only when no early call was made this turn")
    func pauseAsksBoardMemoryWithoutEarly() async throws {
        let router = MomentRouter(turns: [])
        let llm = Self.llm(sender: ToolMarkupTests.TextsSender([]), router: router, speculativeJev: true)
        let rig = await Self.rig(llm)
        await rig.pipeline.push(Self.speech())
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how does paste work"))
        await rig.pipeline.push(Self.silence())
        await rig.settle()
        #expect(await waitUntil { await router.pauseInputs.count == 1 })
        #expect(await router.pauseInputs.first?.asksBoardMemory == true)
    }

    @Test("pause questions: the one schema's final set without request_intelligible and request_finished, the offer answer only with an offer held")
    func pauseQuestions() {
        let plain = VoiceTurnRoutingInput(utterance: "u", messages: [], availableContext: "")
        let keys = Set(VoiceTurnAnswers.questions(.pause, for: plain).keys)
        #expect(keys == Set(VoiceTurnAnswers.questions(.final, for: plain).keys).subtracting(["request_intelligible", "request_finished"]))
        let offered = VoiceTurnRoutingInput(utterance: "u", messages: [], availableContext: "",
                                            pendingOffer: VoicePendingOffer(offer: "o", brief: "b"),
                                            asksBoardMemory: true)
        let withOffer = Set(VoiceTurnAnswers.questions(.pause, for: offered).keys)
        // a1de5c15: needs_board_memory is already in the final set.
        #expect(keys.contains(TurnRouterQuestions.needsBoardMemoryKey))
        #expect(withOffer.subtracting(keys) == ["accepts_pending_offer"])
        #expect(Set(JevAnswers.earlyQuestions.keys) == [TurnRouterQuestions.needsBoardMemoryKey])
    }

    @Test("one trace line per Jev call names its moment, latency, question count and state size")
    func jevCallTraceLine() {
        #expect(JevCallMoment.traceLine(.pause, latencyMilliseconds: 412, questions: 7, stateBytes: 1_234)
                == "jev call moment=pause latency=412ms questions=7 state_bytes=1234")
        #expect(JevCallMoment.allCases.map(\.rawValue) == ["early", "pause", "final", "explain", "post"])
        let bytes = JevCallMoment.stateBytes(["user_utterance": "hi"])
        #expect(bytes == #"{"user_utterance":"hi"}"#.utf8.count)
    }
}
