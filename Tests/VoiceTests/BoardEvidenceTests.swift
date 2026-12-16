import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Compose
@testable import CanvasAssembly
@testable import TestSupport

// Where retrieved board passages go in the voice request, and how retrieval runs beside the turn router.
struct BoardEvidenceTests {

    static let board = UUID(uuidString: "00000000-0000-0000-0000-00000000B0A7")!

    static func passage(_ text: String, id: Int64 = 1) -> BoardPassage {
        BoardPassage(chunk: BoardChunk(id: id, boardID: board, sourceID: "memory:https://example.com/aec",
                                       ordinal: 0, kind: .memory, provenance: "https://example.com/aec",
                                       title: "Capture notes", locator: "section 2", text: text,
                                       recordedAt: Date(timeIntervalSince1970: 1_800_000_000)),
                     score: 0.03)
    }

    static let stable = "You are Canvas.\n\n# WORKING MEMORY\nThe project is a voice board.\n\n"
    static let volatile = "\n# ON THE CANVAS\n- n1: Mic\n\n# IN FLIGHT\nnothing\n"

    static func base() -> VoiceContext.Assembled {
        VoiceContext.Assembled(prompt: stable + volatile, cacheablePrefixLength: stable.count, hasFacts: true)
    }

    static func systemBlocks(_ request: HTTPRequest) throws -> [[String: Any]] {
        let data = try #require(request.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(body["system"] as? [[String: Any]])
    }

    static func systemText(_ request: HTTPRequest) throws -> String {
        try systemBlocks(request).compactMap { $0["text"] as? String }.joined()
    }

    /// What a recording sender kept (`URLRequest`).
    static func systemText(_ request: URLRequest) throws -> String {
        try systemText(HTTPRequest(request))
    }

    // MARK: - Injection position

    @Test("evidence opens the volatile tail; prefix bytes and cacheablePrefixLength are unchanged")
    func evidenceSitsAfterCachedPrefix() throws {
        let base = Self.base()
        let withEvidence = base.addingBoardEvidence([Self.passage("The AEC clips syllables when the reference lags.")])

        #expect(withEvidence.cacheablePrefixLength == base.cacheablePrefixLength)
        #expect(withEvidence.prompt.prefix(base.cacheablePrefixLength) == base.prompt.prefix(base.cacheablePrefixLength))
        let tail = String(withEvidence.prompt.dropFirst(base.cacheablePrefixLength))
        #expect(tail.hasPrefix("\n# RETRIEVED BOARD EVIDENCE"))
        #expect(tail.contains("The AEC clips syllables when the reference lags."))
        #expect(tail.contains("https://example.com/aec"))
        #expect(tail.hasSuffix(Self.volatile), "the canvas and in-flight blocks follow the evidence, unchanged")

        let credential = VoiceCredential(kind: .anthropicAPIKey, token: "t")
        let messages = [ConversationMessage(role: .user, text: "why does the echo canceller drop words")]
        let plain = try Self.systemBlocks(VoiceRequest.build(credential: credential, context: base, messages: messages))
        let evidenced = try Self.systemBlocks(VoiceRequest.build(credential: credential, context: withEvidence,
                                                                 messages: messages))
        let cached = { (blocks: [[String: Any]]) in blocks.first { $0["cache_control"] != nil }?["text"] as? String }
        #expect(cached(plain) != nil)
        #expect(cached(plain) == cached(evidenced), "the provider-cached block is byte-identical")
    }

    @Test("no passages leave the context exactly as it was")
    func noPassagesNoChange() {
        #expect(Self.base().addingBoardEvidence([]) == Self.base())
    }

    // MARK: - LLMProcessor

    struct FixedRetriever: BoardRetrieving {
        let passages: [BoardPassage]
        var delay: Duration = .zero
        func retrieve(query: String) async throws -> [BoardPassage] {
            if delay > .zero { try await Task.sleep(for: delay) }
            return passages
        }
    }

    struct ThrowingRetriever: BoardRetrieving {
        struct IndexUnreadable: Error {}
        func retrieve(query: String) async throws -> [BoardPassage] { throw IndexUnreadable() }
    }

    struct StuckRetriever: BoardRetrieving {
        func retrieve(query: String) async throws -> [BoardPassage] {
            usleep(1_500_000) // a blocked read that ignores cancellation
            return [BoardEvidenceTests.passage("too late")]
        }
    }

    /// Holds its decision until released and records what it was given.
    actor HoldingRouter: VoiceTurnRouting {
        private var continuation: CheckedContinuation<JevAnswers?, Never>?
        private(set) var input: VoiceTurnRoutingInput?

        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            guard moment == .final else { return nil }
            self.input = input
            return await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            continuation?.resume(returning: JevAnswers(turnKind: .init(.respond, confidence: 0.9)))
            continuation = nil
        }
    }

    static func rig(sender: any VoiceStreaming, router: (any VoiceTurnRouting)? = nil,
                    retriever: (any BoardRetrieving)?) async -> ScriptedPipeline {
        await riggedProcessor(sender: sender, router: router, retriever: retriever).0
    }

    static func riggedProcessor(sender: any VoiceStreaming, router: (any VoiceTurnRouting)? = nil,
                                retriever: (any BoardRetrieving)?) async -> (ScriptedPipeline, VoiceTurnNode) {
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, router: router,
                               retriever: retriever, speculativeRetrieval: true, trace: { _ in })
        return (await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"]), llm)
    }

    /// Retrieval starts on the live transcript.
    static func prefetch(_ text: String, into rig: ScriptedPipeline, _ llm: VoiceTurnNode) async {
        await rig.pipeline.push(InterimTranscriptionFrame(text: text))
        await rig.settle(); await llm.prefetch?.settled()
    }

    /// L2 is for the voice-to-voice model only.
    @Test("the speaking request carries the evidence; the router call does not")
    func retrievalRunsBesideRouter() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = HoldingRouter()
        let evidence = "The AEC clips syllables when the reference lags."
        let (rig, llm) = await Self.riggedProcessor(
            sender: sender, router: router,
            retriever: FixedRetriever(passages: [Self.passage(evidence)], delay: .milliseconds(40)))
        await Self.prefetch("why does the echo canceller drop words", into: rig, llm)

        let push = Task { await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "why does the echo canceller drop words")) }
        #expect(await waitUntil(5) { sender.requests.count == 1 }, "the request is sent while the router is still deciding")
        let request = try #require(sender.requests.first)
        #expect(try Self.systemText(request).contains(evidence))
        #expect(await waitUntil(5) { await router.input != nil })
        #expect(await router.input?.availableContext.contains(evidence) == false, "Jev never sees L2 passages")
        #expect(await router.input?.availableContext.contains("# WORKING MEMORY") == true,
                "Jev still reads the resident context")

        await router.release()
        await push.value
        await rig.settle()
    }

    @Test("the router does not wait for retrieval")
    func routerDoesNotWaitForRetrieval() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = HoldingRouter()
        let retriever = HeldRetriever()
        let rig = await Self.rig(sender: sender, router: router, retriever: retriever)
        await rig.pipeline.push(InterimTranscriptionFrame(text: "What does this project do?"))
        #expect(await waitUntil(5) { await retriever.started })
        let push = Task { await rig.pipeline.push(LLMProcessorTests.requestFrame()) }
        #expect(await waitUntil(5) { await router.input != nil }, "the router started while retrieval was still held")
        #expect(await !retriever.finished)
        await retriever.release()
        await router.release()
        await push.value
    }

    /// Holds its answer until released, so a test can tell what ran while retrieval was still out, without
    /// timing anything.
    actor HeldRetriever: BoardRetrieving {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var started = false
        private(set) var finished = false
        func retrieve(query: String) async throws -> [BoardPassage] {
            started = true
            await withCheckedContinuation { continuation = $0 }
            finished = true
            return []
        }
        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    @Test("a retriever that throws leaves the request byte-identical to one whose retrieval found nothing")
    func retrievalFailureFailsOpen() async throws {
        let plainSender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let plain = await Self.rig(sender: plainSender, retriever: FixedRetriever(passages: []))
        await plain.pipeline.push(LLMProcessorTests.requestFrame())
        await plain.settle()

        let failingSender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let failing = await Self.rig(sender: failingSender, retriever: ThrowingRetriever())
        await failing.pipeline.push(LLMProcessorTests.requestFrame())
        await failing.settle()

        let expected = try Self.systemText(try #require(plainSender.requests.first))
        #expect(try Self.systemText(try #require(failingSender.requests.first)) == expected)
        #expect(await failing.types(at: 1).contains("LLMResponseEndFrame"))
    }

    @Test("a stuck retrieval never delays the turn; it goes ahead at once without evidence")
    func stuckRetrievalIsAbandoned() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let rig = await Self.rig(sender: sender, retriever: StuckRetriever())
        await rig.pipeline.push(InterimTranscriptionFrame(text: "What does this project do?"))
        let clock = ContinuousClock()
        let started = clock.now
        let push = Task { await rig.pipeline.push(LLMProcessorTests.requestFrame()) }
        #expect(await waitUntil(5) { sender.requests.count == 1 })
        #expect(clock.now - started < .milliseconds(1_000))
        #expect(try !Self.systemText(try #require(sender.requests.first)).contains("too late"))
        await push.value
    }
}
