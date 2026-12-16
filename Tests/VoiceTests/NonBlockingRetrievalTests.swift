import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Compose
@testable import Stage
@testable import CanvasAssembly
@testable import TestSupport

// Step 3: retrieval never blocks the voice turn.
struct NonBlockingRetrievalTests {
    static let evidence = "The ring buffer holds four seconds of audio."

    /// Answers every retrieval at once and records the queries.
    actor RecordingRetriever: BoardRetrieving {
        let passages: [BoardPassage]
        private(set) var retrieved: [String] = []
        private(set) var recalled: [String] = []
        init(_ passages: [BoardPassage]) { self.passages = passages }
        func retrieve(query: String) async throws -> [BoardPassage] { retrieved.append(query); return passages }
        func recall(query: String) async throws -> [BoardPassage] { recalled.append(query); return passages }
    }

    /// Never answers a retrieval until released.
    actor HeldRetriever: BoardRetrieving {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var calls = 0
        let passages: [BoardPassage]
        init(_ passages: [BoardPassage] = []) { self.passages = passages }
        func retrieve(query: String) async throws -> [BoardPassage] {
            calls += 1
            await withCheckedContinuation { waiters.append($0) }
            return passages
        }
        func recall(query: String) async throws -> [BoardPassage] { try await retrieve(query: query) }
        func release() { waiters.forEach { $0.resume() }; waiters = [] }
    }

    final class FakeFallback: RecallFallback, @unchecked Sendable {
        final class Dispatch: RecallDispatch, @unchecked Sendable {
            let answered: Bool
            private let lock = NSLock()
            private var cancelled = false
            init(answered: Bool) { self.answered = answered }
            var wasCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
            func cancelIfUnanswered() async -> Bool {
                guard !answered else { return false }
                lock.withLock { cancelled = true }
                return true
            }
        }
        private let lock = NSLock()
        private var questions: [String] = []
        let dispatch: Dispatch
        init(agentAlreadyAnswered: Bool = false) { dispatch = Dispatch(answered: agentAlreadyAnswered) }
        var dispatched: [String] { lock.lock(); defer { lock.unlock() }; return questions }
        func dispatch(question: String) async -> (any RecallDispatch)? {
            lock.withLock { questions.append(question) }
            return dispatch
        }
    }

    static func rig(sender: any VoiceStreaming, retriever: (any BoardRetrieving)?,
                    fallback: (any RecallFallback)? = nil,
                    recallBudget: Duration = .milliseconds(100),
                    recallLateWindow: Duration = .milliseconds(600)) async -> (ScriptedPipeline, VoiceTurnNode) {
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, retriever: retriever,
                               speculativeRetrieval: true, recallBudget: recallBudget,
                               recallLateWindow: recallLateWindow, trace: { _ in })
        return (await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"]), llm)
    }

    static func request(_ text: String) -> LLMRequestFrame {
        LLMRequestFrame(messages: [ConversationMessage(role: .user, text: text)], userUtterance: text)
    }

    // MARK: - The prefetch on its own

    @Test("content words ignore case, punctuation and filler")
    func contentWords() {
        #expect(BoardRetrievalPrefetch.contentWords("How long is the ring buffer?")
                == BoardRetrievalPrefetch.contentWords("so how long is the ring buffer"))
        #expect(BoardRetrievalPrefetch.contentWords("how long is the ring buffer")
                != BoardRetrievalPrefetch.contentWords("how long is the ring"))
        #expect(BoardRetrievalPrefetch.contentWords("um, the").isEmpty)
    }

    @Test("a ready, matching result is used; a mismatching one is not; neither waits")
    func prefetchMatches() async {
        let retriever = RecordingRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let prefetch = BoardRetrievalPrefetch(retriever: retriever)
        await prefetch.offer("how long is the ring buffer")
        await prefetch.settled()
        #expect(await prefetch.take(for: "What does this project do?") == nil)

        await prefetch.offer("how long is the ring buffer")
        await prefetch.settled()
        #expect(await prefetch.take(for: "How long is the ring buffer?")?.first?.text == Self.evidence)
    }

    @Test("a result still running is not waited for")
    func prefetchNotReady() async {
        let retriever = HeldRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let prefetch = BoardRetrievalPrefetch(retriever: retriever)
        await prefetch.offer("how long is the ring buffer")
        #expect(await waitUntil(5) { await retriever.calls == 1 })
        #expect(await prefetch.take(for: "how long is the ring buffer") == nil)
        await retriever.release()
    }

    @Test("a result is discarded when its turn ends, used or not, and a late one is ignored")
    func prefetchIsKeyedToItsTurn() async {
        let retriever = RecordingRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let prefetch = BoardRetrievalPrefetch(retriever: retriever)
        await prefetch.offer("how long is the ring buffer")
        await prefetch.settled()
        await prefetch.endTurn()
        #expect(await prefetch.take(for: "how long is the ring buffer") == nil, "an unused result never carries over")

        await prefetch.offer("how long is the ring buffer")
        await prefetch.settled()
        #expect(await prefetch.take(for: "how long is the ring buffer") != nil)
        #expect(await prefetch.take(for: "how long is the ring buffer") == nil, "a used result is gone")

        let held = HeldRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let late = BoardRetrievalPrefetch(retriever: held)
        await late.offer("how long is the ring buffer")
        #expect(await waitUntil(5) { await held.calls == 1 })
        await late.endTurn()
        await held.release()
        await late.settled()
        #expect(await late.take(for: "how long is the ring buffer") == nil, "a result that lands after its turn is dropped")
    }

    // MARK: - LLMProcessor

    @Test("partials start retrieval; the request uses the ready, matching result")
    func requestUsesReadyPrefetch() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let retriever = RecordingRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let (rig, llm) = await Self.rig(sender: sender, retriever: retriever)
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is"))
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is the ring buffer"))
        await rig.settle(); await llm.prefetch?.settled()
        #expect(await retriever.retrieved.last == "how long is the ring buffer")

        await rig.pipeline.push(Self.request("How long is the ring buffer?"))
        await rig.settle()
        #expect(try BoardEvidenceTests.systemText(try #require(sender.requests.first)).contains(Self.evidence))
    }

    @Test("the request never waits for a retrieval still running")
    func requestDoesNotWait() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let retriever = HeldRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let (rig, _) = await Self.rig(sender: sender, retriever: retriever)
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is the ring buffer"))
        #expect(await waitUntil(5) { await retriever.calls == 1 })
        let push = Task { await rig.pipeline.push(Self.request("how long is the ring buffer")) }
        #expect(await waitUntil(5) { sender.requests.count == 1 }, "sent while retrieval is still held")
        #expect(try !BoardEvidenceTests.systemText(try #require(sender.requests.first)).contains(Self.evidence))
        await retriever.release()
        await push.value
    }

    @Test("a request with no partials, or with different words, carries no evidence")
    func mismatchCarriesNoEvidence() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text", "anthropic-text"])
        let retriever = RecordingRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let (rig, llm) = await Self.rig(sender: sender, retriever: retriever)
        await rig.pipeline.push(Self.request("how long is the ring buffer"))
        await rig.settle()
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is the ring buffer"))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(Self.request("what is the weather tomorrow"))
        await rig.settle()
        #expect(sender.requests.count == 2)
        for request in sender.requests {
            #expect(try !BoardEvidenceTests.systemText(request).contains(Self.evidence))
        }
    }

    // MARK: - Nothing retrieved outlives its turn

    @Test("an unused prefetch is never carried into the next turn, even when the next words match")
    func unusedPrefetchDoesNotCarry() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text", "anthropic-text"])
        let retriever = RecordingRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let (rig, llm) = await Self.rig(sender: sender, retriever: retriever)
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is the ring buffer"))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(Self.request("what is the weather tomorrow"))
        await rig.settle()
        // The next turn says the prefetched words, with no partials of its own.
        await rig.pipeline.push(Self.request("how long is the ring buffer"))
        await rig.settle()
        #expect(sender.requests.count == 2)
        for request in sender.requests {
            #expect(try !BoardEvidenceTests.systemText(request).contains(Self.evidence))
        }
    }

    @Test("a final transcript with no request still ends the turn's prefetch")
    func transcriptEndsPrefetch() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let retriever = RecordingRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let (rig, llm) = await Self.rig(sender: sender, retriever: retriever)
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is the ring buffer"))
        await rig.settle(); await llm.prefetch?.settled()
        // The gate took this transcript as an answer: no request was made.
        await rig.pipeline.push(TranscriptionFrame(text: "how long is the ring buffer"))
        await rig.pipeline.push(Self.request("how long is the ring buffer"))
        await rig.settle()
        #expect(try !BoardEvidenceTests.systemText(try #require(sender.requests.first)).contains(Self.evidence))
    }

    @Test("the next turn keeps files in play but no recall nudge from this one")
    func nothingRetrievedOutlivesItsTurn() async throws {
        let store = ConversationHistoryStore()
        let sender = ToolMarkupTests.TextsSender([
            RecallToolTests.toolStream(text: "Let me check.", tool: "recall", json: #"{"query": "ring buffer"}"#),
            ToolMarkupTests.textStream(["It holds four seconds."]),
            ToolMarkupTests.textStream(["You're welcome."]),
        ])
        let retriever = RecordingRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, retriever: retriever,
                               speculativeRetrieval: true, trace: { _ in })
        let replies = SpokenReplyHistory(store: store)
        let rig = await ScriptedPipeline.make(
            [UserContextAggregator(store: store), llm, AssistantContextAggregator(replies: replies),
             PlaybackReports(replies)],
            names: ["user", "llm", "assistant", "tail"])

        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is the ring buffer"))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(TranscriptionFrame(text: "how long is the ring buffer"))
        #expect(await waitUntil(5) { sender.requests.count == 2 })
        await rig.settle()
        let turnOne = sender.requests.map { (try? BoardEvidenceTests.systemText($0)) ?? "" }
        #expect(turnOne.allSatisfy { $0.contains(Self.evidence) }, "turn one had its evidence")

        await rig.pipeline.push(TranscriptionFrame(text: "thanks"))
        #expect(await waitUntil(5) { sender.requests.count == 3 })
        await rig.settle()
        let next = try #require(sender.requests.last)
        let system = try BoardEvidenceTests.systemText(next)
        #expect(system.contains(Self.evidence), "files in play persist across turns")
        #expect(!system.contains("# RETRIEVED BOARD EVIDENCE"))
        #expect(!system.contains("# RECALLED FROM BOARD MEMORY"))
        let body = try LLMProcessorTests.body(next)
        let messages = try #require(body["messages"] as? [[String: Any]])
        let history = messages.map { ($0["content"] as? String) ?? "\($0["content"] ?? "")" }.joined(separator: "\n")
        #expect(!history.contains("Recall found"), "no recall nudge in the history: \(history)")
        #expect(!history.contains(Self.evidence))
        let stored = await store.messages.map(\.text).joined(separator: "\n")
        #expect(!stored.contains("Recall found"))
        #expect(!stored.contains(Self.evidence))
    }

    // MARK: - Recall's one-second limit

    static func recallSender(extra: [String] = []) -> ToolMarkupTests.TextsSender {
        ToolMarkupTests.TextsSender([
            RecallToolTests.toolStream(text: "", tool: "recall", json: #"{"query": "ring buffer length"}"#),
        ] + extra)
    }

    @Test("a recall past its budget does not dispatch a background agent")
    func slowRecallDoesNotDispatch() async throws {
        let sender = Self.recallSender(extra: [ToolMarkupTests.textStream(["I couldn't find that locally."])])
        let retriever = HeldRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let fallback = FakeFallback()
        let (rig, _) = await Self.rig(sender: sender, retriever: retriever, fallback: fallback,
                                      recallBudget: .milliseconds(50), recallLateWindow: .milliseconds(200))
        await rig.pipeline.push(Self.request("how long is the ring buffer"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()
        #expect(fallback.dispatched.isEmpty)
        let spoken = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(spoken.contains("I couldn't find that locally."))
        #expect(sender.requests.count == 2)
        await retriever.release()
    }

    @Test("retrieval that lands in the late window is used without dispatch")
    func lateRecallUsesEvidence() async throws {
        let sender = Self.recallSender(extra: [ToolMarkupTests.textStream(["It holds four seconds."])])
        let retriever = HeldRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let fallback = FakeFallback()
        let (rig, _) = await Self.rig(sender: sender, retriever: retriever, fallback: fallback,
                                      recallBudget: .milliseconds(50), recallLateWindow: .seconds(5))
        let push = Task { await rig.pipeline.push(Self.request("how long is the ring buffer")) }
        #expect(await waitUntil(5) { await retriever.calls == 1 })
        await retriever.release()
        await push.value
        await rig.settle()
        #expect(fallback.dispatched.isEmpty)
        #expect(sender.requests.count == 2)
        #expect(try BoardEvidenceTests.systemText(try #require(sender.requests.last)).contains(Self.evidence))
        let spoken = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(spoken.contains("It holds four seconds."))
    }

    @Test("late retrieval is still used even when a fallback dispatcher was supplied")
    func lateRecallIgnoresLegacyFallback() async throws {
        let sender = Self.recallSender(extra: [ToolMarkupTests.textStream(["It holds four seconds."])])
        let retriever = HeldRetriever([BoardEvidenceTests.passage(Self.evidence)])
        let fallback = FakeFallback(agentAlreadyAnswered: true)
        let (rig, _) = await Self.rig(sender: sender, retriever: retriever, fallback: fallback,
                                      recallBudget: .milliseconds(50), recallLateWindow: .seconds(5))
        let push = Task { await rig.pipeline.push(Self.request("how long is the ring buffer")) }
        #expect(await waitUntil(5) { await retriever.calls == 1 })
        await retriever.release()
        await push.value
        await rig.settle()
        #expect(fallback.dispatched.isEmpty)
        #expect(sender.requests.count == 2)
    }

    @Test("a recall inside its budget sends nothing to the background")
    func fastRecallDoesNotDispatch() async throws {
        let sender = Self.recallSender(extra: [ToolMarkupTests.textStream(["It holds four seconds."])])
        let fallback = FakeFallback()
        let (rig, _) = await Self.rig(sender: sender,
                                      retriever: RecordingRetriever([BoardEvidenceTests.passage(Self.evidence)]),
                                      fallback: fallback, recallBudget: .seconds(1))
        await rig.pipeline.push(Self.request("how long is the ring buffer"))
        #expect(await waitUntil(5) { sender.requests.count == 2 })
        await rig.settle()
        #expect(fallback.dispatched.isEmpty)
        #expect(sender.requests.count == 2)
        let spoken = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(spoken.components(separatedBy: ReplyProcessor.recallLookupLine).count == 2)
    }

    @Test("the recall budget is one second")
    func recallBudgetIsOneSecond() {
        #expect(ReplyProcessor.defaultRecallBudget == .seconds(1))
    }
}
