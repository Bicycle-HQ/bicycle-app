import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import CanvasAssembly
@testable import Decide
@testable import TestSupport

// While the person is still speaking, the partial transcript goes to Jev with the turn's own questions.
struct SpeculativeJevTests {
    /// Records each speculative ask and holds it until released.
    actor HeldAsker {
        private(set) var asked: [String] = []
        private var waiters: [CheckedContinuation<JevAnswers?, Never>] = []

        func ask(_ input: VoiceTurnRoutingInput) async -> JevAnswers? {
            asked.append(input.utterance)
            return await withCheckedContinuation { waiters.append($0) }
        }

        func releaseAll() {
            while !waiters.isEmpty { releaseOne() }
        }

        func releaseOne() {
            guard !waiters.isEmpty else { return }
            waiters.removeFirst().resume(returning: JevAnswers(turnKind: .init(.respond, confidence: 0.9)))
        }
    }

    static func input(_ partial: String) -> VoiceTurnRoutingInput {
        VoiceTurnRoutingInput(utterance: partial, messages: [], availableContext: "")
    }

    static func scheduler(_ asker: HeldAsker) -> SpeculativeTurnRouter {
        SpeculativeTurnRouter(ask: { try await asker.ask($0) }, trace: { _ in })
    }

    /// The speculative call is made at the pause after speech, not on each partial.
    static func speakThenPause(_ partial: String, operationID: UUID? = nil, rig: ScriptedPipeline) async {
        await rig.pipeline.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        await rig.pipeline.push(InterimTranscriptionFrame(text: partial, operationID: operationID))
        await rig.pipeline.push(VoiceActivityFrame(probability: 0, isAboveThreshold: false))
    }

    @Test("speculative answer and final comparison carry the same operation ID")
    func traceCorrelation() async {
        let operationID = UUID(uuidString: "58FEC549-19A6-4420-A0F8-3CF0BA04A905")!
        let trace = TraceLog()
        let scheduler = SpeculativeTurnRouter(
            ask: { _ in JevAnswers(turnKind: .init(.respond, confidence: 0.9)) },
            trace: { trace.accept($0) }
        )
        await scheduler.offer(VoiceTurnRoutingInput(
            utterance: "use Opus", messages: [], availableContext: "", operationID: operationID
        ))
        await scheduler.settled()
        let answer = await scheduler.endTurn()
        let comparison = SpeculativeTurnRouter.comparison(
            answer, final: JevAnswers(turnKind: .init(.respond, confidence: 0.9)),
            utterance: "use Opus", decidedAt: ContinuousClock.now,
            operationID: operationID
        )
        #expect(trace.contains("speculative jev op=\(operationID) partial="))
        #expect(comparison.contains("speculative jev op=\(operationID) compare"))
    }

    /// Every partial with words no answered or in-flight partial has is sent; several calls may be in flight.
    @Test("partials with new words are sent while a call is in flight")
    func newWordsSentWhileInFlight() async {
        let asker = HeldAsker()
        let scheduler = Self.scheduler(asker)
        await scheduler.offer(Self.input("how long"))
        #expect(await waitUntil { await asker.asked.count == 1 })
        await scheduler.offer(Self.input("how long is"))
        await scheduler.offer(Self.input("how long is the ring buffer"))
        #expect(await waitUntil { await asker.asked.count == 3 })
        #expect(await asker.asked == ["how long", "how long is", "how long is the ring buffer"])
        await asker.releaseAll()
    }

    @Test("words already asked, in flight or answered, are not sent again")
    func sameWordsNotResent() async {
        let asker = HeldAsker()
        let scheduler = Self.scheduler(asker)
        await scheduler.offer(Self.input("how long"))
        await scheduler.offer(Self.input("how long is the ring buffer"))
        #expect(await waitUntil { await asker.asked.count == 2 })
        // The same text again while its call is in flight is not new.
        await scheduler.offer(Self.input("how long is the ring buffer"))
        await asker.releaseOne()
        await asker.releaseOne()
        try? await Task.sleep(for: .milliseconds(50))
        // Nor once it was answered.
        await scheduler.offer(Self.input("How long is the ring buffer"))
        try? await Task.sleep(for: .milliseconds(50))
        let asked = await asker.asked
        #expect(asked == ["how long", "how long is the ring buffer"], "got \(asked)")
        await asker.releaseAll()
    }

    /// Counts the final turn call and the speculative call apart.
    actor CountingRouter: SplitJevRouter {
        private(set) var turnCalls = 0
        private(set) var turnOperationIDs: [UUID?] = []
        private(set) var speculativeCalls: [String] = []
        private(set) var speculativeOperationIDs: [UUID?] = []

        func finalAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            turnCalls += 1
            turnOperationIDs.append(input.operationID)
            return JevAnswers(turnKind: .init(.respond, confidence: 0.9))
        }

        func pauseAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            speculativeCalls.append(input.utterance)
            speculativeOperationIDs.append(input.operationID)
            // A large answer: an island, so the final check is made (`Decide.needsFinalCheck` skips it only
            // for a spoken-only answer).
            return JevAnswers(turnKind: .init(.respond, confidence: 0.9), answerSize: .init(score: 3, confidence: 0.9))
        }

    }

    @Test("partial and final Jev decisions use the ASR operation ID")
    func partialAndFinalUseSameOperationID() async throws {
        let operationID = UUID(uuidString: "4E1FB078-72A4-4B56-B470-1F042DAE6982")!
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = CountingRouter()
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, router: router,
                               speculativeJev: true, trace: { _ in })
        let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
        await Self.speakThenPause("use Opus", operationID: operationID, rig: rig)
        await rig.settle()
        _ = await waitUntil { await router.speculativeOperationIDs.count == 1 }
        await llm.speculativeJev?.settled()
        await rig.pipeline.push(LLMRequestFrame(
            messages: [ConversationMessage(role: .user, text: "use Opus")],
            userUtterance: "use Opus", operationID: operationID
        ))
        await rig.settle()
        #expect(await router.speculativeOperationIDs == [operationID])
        #expect(await router.turnOperationIDs == [operationID])
    }

    @Test("off: the pause makes no speculative call; on: it does; the final call is made once either way")
    func settingGatesSpeculation() async throws {
        for on in [false, true] {
            let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
            let router = CountingRouter()
            let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                                   context: { BoardEvidenceTests.base() }, router: router,
                                   speculativeJev: on, trace: { _ in })
            let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
            #expect((await llm.speculativeJev == nil) == !on)
            await Self.speakThenPause("how long is the ring buffer", rig: rig)
            await rig.settle()
            if on { _ = await waitUntil { await router.speculativeCalls.count == 1 } }
            await llm.speculativeJev?.settled()
            #expect(await router.speculativeCalls == (on ? ["how long is the ring buffer"] : []))
            await rig.pipeline.push(NonBlockingRetrievalTests.request("how long is the ring buffer"))
            await rig.settle()
            _ = await waitUntil(2) { await router.turnCalls >= 1 }
            let turnCalls = await router.turnCalls
            #expect(turnCalls == 1, "final turn calls: \(turnCalls)")
            #expect(await router.speculativeCalls.count == (on ? 1 : 0))
        }
    }

    // MARK: -: the speculative call carries the final call's context

    /// Records every input, speculative and final.
    actor RecordingRouter: SplitJevRouter {
        private(set) var speculative: [VoiceTurnRoutingInput] = []
        private(set) var final: [VoiceTurnRoutingInput] = []

        func finalAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            final.append(input)
            return JevAnswers(turnKind: .init(.respond, confidence: 0.9))
        }

        func pauseAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            speculative.append(input)
            // A yes to board memory, so speculative RAG runs.
            return JevAnswers(turnKind: .init(.respond, confidence: 0.9),
                              answerSize: .init(score: 3, confidence: 0.9), needsBoardMemory: 0.9)
        }

    }

    @Test("first turn: the speculative input carries the context the final call sends for the same utterance")
    func firstTurnSpeculativeContextMatchesFinal() async throws {
        let utterance = "how long is the ring buffer"
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = RecordingRouter()
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, router: router,
                               speculativeJev: true, trace: { _ in })
        let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
        await Self.speakThenPause(utterance, rig: rig)
        await rig.settle()
        _ = await waitUntil { await router.speculative.count == 1 }
        await llm.speculativeJev?.settled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request(utterance))
        await rig.settle()
        _ = await waitUntil(2) { await router.final.count >= 1 }

        let speculative = try #require(await router.speculative.first)
        let final = try #require(await router.final.first)
        #expect(!speculative.availableContext.isEmpty)
        #expect(speculative.availableContext == final.availableContext)
        #expect(speculative.messages == final.messages)
        #expect(speculative.runningBackgroundTasks == final.runningBackgroundTasks)
    }

    @Test("a prefetch result ready before a partial is in that partial's speculative input")
    func readyPrefetchReachesSpeculativeInput() async throws {
        let evidence = NonBlockingRetrievalTests.evidence
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = RecordingRouter()
        let retriever = NonBlockingRetrievalTests.RecordingRetriever([BoardEvidenceTests.passage(evidence)])
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, router: router,
                               retriever: retriever, speculativeRetrieval: true,
                               speculativeJev: true, trace: { _ in })
        let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
        await Self.speakThenPause("how long is the ring buffer", rig: rig)
        await rig.settle()
        // The search starts on Jev's board-memory yes.
        #expect(await waitUntil { await retriever.retrieved.count == 1 })
        await llm.speculativeJev?.settled()
        await llm.prefetch?.settled()
        await Self.speakThenPause("how long is the ring buffer today", rig: rig)
        await rig.settle()
        _ = await waitUntil { await router.speculative.count == 2 }
        await llm.speculativeJev?.settled()

        let inputs = await router.speculative
        #expect(inputs.count == 2)
        let later = try #require(inputs.last)
        #expect(later.utterance == "how long is the ring buffer today")
        #expect(later.availableContext.contains(evidence))
    }

    // MARK: -: speculative RAG starts on Jev's board-memory yes

    /// Answers each speculative call with the next `needs_board_memory` score in its list.
    actor BoardMemoryRouter: SplitJevRouter {
        private var scores: [Double]
        private(set) var speculative: [String] = []
        init(_ scores: [Double]) { self.scores = scores }

        func finalAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            JevAnswers(turnKind: .init(.respond, confidence: 0.9))
        }

        func pauseAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            speculative.append(input.utterance)
            let score = scores.isEmpty ? 0 : scores.removeFirst()
            return JevAnswers(turnKind: .init(.respond, confidence: 0.9), needsBoardMemory: score)
        }

    }

    @Test("Jev on: no search before a board-memory yes, one on the partial that got it, and later partials still search")
    func boardMemoryYesOpensSpeculativeRAG() async throws {
        let trace = TraceLog()
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = BoardMemoryRouter([0.2, 0.8, 0.1])
        let retriever = SpeculativeRAGTests.FileRetriever()
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, router: router,
                               retriever: retriever, speculativeRetrieval: true,
                               speculativeJev: true, trace: { trace.accept($0) })
        let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])

        await Self.speakThenPause("hello canvas", rig: rig)
        await rig.settle()
        _ = await waitUntil { await router.speculative.count == 1 }
        await llm.speculativeJev?.settled()
        await llm.prefetch?.settled()
        #expect(await retriever.retrieved.isEmpty, "0.2 is below the cut-off: nothing searched")

        await Self.speakThenPause("how long is the ring buffer", rig: rig)
        await rig.settle()
        #expect(await waitUntil { await retriever.retrieved.count == 1 })
        await llm.speculativeJev?.settled()
        #expect(await retriever.retrieved == ["how long is the ring buffer"])
        await llm.prefetch?.settled()

        // The third answer is a no; it does not close the search.
        await Self.speakThenPause("how long is the ring buffer today", rig: rig)
        await rig.settle()
        #expect(await waitUntil { await retriever.retrieved.count == 2 })
        await llm.speculativeJev?.settled()
        #expect(await retriever.retrieved.last == "how long is the ring buffer today")
        let opened = trace.lines.filter { $0.contains("speculative rag opened by jev") }
        #expect(opened.count == 1, "traced once per turn: \(opened)")
        #expect(opened.first?.contains("needs_board_memory=0.80") == true)
        #expect(opened.first?.contains("partial=\"how long is the ring buffer\"") == true)
    }

    @Test("Jev off: speculative RAG searches every partial with new words, as before")
    func jevOffSearchesEveryPartial() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = BoardMemoryRouter([0, 0])
        let retriever = SpeculativeRAGTests.FileRetriever()
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, router: router,
                               retriever: retriever, speculativeRetrieval: true,
                               speculativeJev: false, trace: { _ in })
        let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is"))
        await rig.settle()
        await llm.prefetch?.settled()
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is the ring buffer"))
        await rig.settle()
        await llm.prefetch?.settled()
        #expect(await retriever.retrieved == ["how long is", "how long is the ring buffer"])
        #expect(await router.speculative.isEmpty)
    }

    @Test("needs_board_memory is listed with its cut-offs and asked early, at the pause and at the final")
    func boardMemoryQuestionDefinedOnce() throws {
        let input = VoiceTurnRoutingInput(utterance: "what did we decide", messages: [], availableContext: "",
                                          asksBoardMemory: true)
        let pause = VoiceTurnAnswers.questions(.pause, for: input)
        let final = VoiceTurnAnswers.questions(.final, for: input)
        #expect(pause["needs_board_memory"] != nil)
        #expect(VoiceTurnAnswers.questions(.early, for: input)["needs_board_memory"] != nil)
        // a1de5c15: asked on the final call too; d7de3ff3: it also feeds the combined about-project cuts.
        #expect(final["needs_board_memory"] != nil)
        let entry = try #require(TurnRouterQuestions.catalog.first { $0.key == "needs_board_memory" })
        #expect(entry.cuts == [.needsBoardMemory, .aboutProjectAct, .aboutProjectAsk])
        #expect(entry.type == "noul")
        #expect(entry.instructions
                == "Does answering need information from this board's documents or memory, beyond the conversation?")
        #expect(JevThresholds.shipped.needsBoardMemory == 0.5)
        // A missing answer is no yes.
        let answers: [String: Any] = [
            "turn_kind": ["choice": "respond", "confidence": 0.9],
            "needs_work": ["noul": 0.1],
        ]
        func read(_ answers: [String: Any]) throws -> JevAnswers {
            try VoiceTurnAnswers.turnAnswers(answers)
        }
        #expect(try read(answers).needsBoardMemory == nil)
        var answered = answers
        answered["needs_board_memory"] = ["noul": 0.7]
        #expect(try read(answered).needsBoardMemory == 0.7)
    }
}
