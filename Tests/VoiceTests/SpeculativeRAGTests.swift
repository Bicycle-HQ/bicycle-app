import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Decide
@testable import CanvasAssembly
@testable import TestSupport

// "Speculative RAG" is a global switch, off by default.
struct SpeculativeRAGTests {
    static let wholeText = "# Ring buffer\n\nThe ring buffer holds four seconds of audio.\n\n"
        + "It is written by the capture thread and read by the echo canceller."
    static let editedText = "# Ring buffer\n\nThe ring buffer now holds eight seconds of audio."

    static func file(_ text: String) -> BoardFile {
        BoardFile(sourceID: "doc:docs/ring.md", path: "docs/ring.md", title: "Ring buffer", kind: .doc,
                  date: Date(timeIntervalSince1970: 1_800_000_000), text: text, whole: true)
    }

    /// A retriever with a store behind it: its own `files(for:)` returns the whole file, and its own
    /// `reload(_:)` returns the file as it is now.
    actor FileRetriever: BoardRetrieving {
        private(set) var retrieved: [String] = []
        private var current: String
        init(_ text: String = SpeculativeRAGTests.wholeText) { current = text }
        func edit(_ text: String) { current = text }
        func retrieve(query: String) async throws -> [BoardPassage] {
            retrieved.append(query)
            return [BoardEvidenceTests.passage("ring buffer snippet")]
        }
        func files(for passages: [BoardPassage]) async -> [BoardFile] {
            passages.isEmpty ? [] : [SpeculativeRAGTests.file(current)]
        }
        func reload(_ files: [BoardFile]) async -> [String: BoardFile?] {
            Dictionary(uniqueKeysWithValues: files.map { ($0.sourceID, .some(SpeculativeRAGTests.file(current))) })
        }
    }

    /// Answers the turn at once; holds the per-file scoring until released.
    actor FileScoringRouter: SplitJevRouter {
        private(set) var turnInputs: [VoiceTurnRoutingInput] = []
        private(set) var fileInputs: [VoiceTurnRoutingInput] = []
        private var waiter: CheckedContinuation<[String: Double], Never>?
        struct JevDown: Error {}
        let failing: Bool
        init(failing: Bool = false) { self.failing = failing }

        func finalAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            turnInputs.append(input)
            return JevAnswers(turnKind: .init(.respond, confidence: 0.9))
        }


        func routeFiles(_ input: VoiceTurnRoutingInput) async throws -> [String: Double] {
            fileInputs.append(input)
            if failing { throw JevDown() }
            return await withCheckedContinuation { waiter = $0 }
        }

        var holding: Bool { waiter != nil }

        func release(_ probabilities: [String: Double]) {
            waiter?.resume(returning: probabilities)
            waiter = nil
        }
    }

    static func rig(sender: any VoiceStreaming, router: (any VoiceTurnRouting)? = nil,
                    retriever: any BoardRetrieving, speculative: Bool) async -> (ScriptedPipeline, VoiceTurnNode) {
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, router: router,
                               retriever: retriever, speculativeRetrieval: speculative, trace: { _ in })
        return (await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"]), llm)
    }

    static let question = "how long is the ring buffer"

    // MARK: - 1. The switch

    @Test("Speculative RAG is off by default and survives a round trip through the settings rows")
    func settingDefaultsOff() {
        #expect(!BoardRetrievalSettings().speculative)
        #expect(!BoardRetrievalSettings(rows: [:]).speculative)
        #expect(BoardRetrievalSettings.fieldNames.contains(BoardRetrievalSettings.speculativeKey))
        let on = BoardRetrievalSettings(enabled: true, speculative: true)
        #expect(on.rows[BoardRetrievalSettings.speculativeKey] == "true")
        #expect(BoardRetrievalSettings(rows: on.rows) == on)
    }

    @Test("off: partials start no search, and the turn's request carries no searched files")
    func offSearchesNothing() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let retriever = FileRetriever()
        let (rig, llm) = await Self.rig(sender: sender, retriever: retriever, speculative: false)
        #expect(await llm.prefetch == nil)
        await rig.pipeline.push(InterimTranscriptionFrame(text: "how long is"))
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle()
        await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question))
        await rig.settle()
        await rig.pipeline.push(TranscriptionFrame(text: Self.question))
        await rig.settle()
        #expect(await retriever.retrieved.isEmpty, "no automatic search on partials or at turn end")
        let request = try #require(sender.requests.first)
        #expect(try !BoardEvidenceTests.systemText(request).contains(Self.wholeText))
        let tools = (try LLMProcessorTests.body(request)["tools"] as? [[String: Any]] ?? [])
            .compactMap { $0["name"] as? String }
        #expect(tools.contains("recall"), "recall is still offered")
    }

    @Test("on: partials start the search and its ready files join the request")
    func onSearchesWhileSpeaking() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let retriever = FileRetriever()
        let (rig, llm) = await Self.rig(sender: sender, retriever: retriever, speculative: true)
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle(); await llm.prefetch?.settled()
        #expect(await retriever.retrieved == [Self.question])
        await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question))
        await rig.settle()
        #expect(try BoardEvidenceTests.systemText(try #require(sender.requests.first)).contains(Self.wholeText))
    }

    @Test("initial Jev routing sees the same ready files as the voice request")
    func initialRouterSeesPrefetchedFiles() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = FileScoringRouter()
        let (rig, llm) = await Self.rig(sender: sender, router: router,
                                        retriever: FileRetriever(), speculative: true)
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question))
        await rig.settle()
        #expect(await router.turnInputs.first?.availableContext.contains(Self.wholeText) == true)
        #expect(try BoardEvidenceTests.systemText(try #require(sender.requests.first)).contains(Self.wholeText))
        if await router.holding { await router.release([:]) }
    }

    // MARK: - 4. Whole files through `any BoardRetrieving`

    @Test("a file under 8k tokens reaches the voice request whole through any BoardRetrieving")
    func wholeFileThroughExistential() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let retriever: any BoardRetrieving = FileRetriever()
        let (rig, llm) = await Self.rig(sender: sender, retriever: retriever, speculative: true)
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question))
        await rig.settle()
        #expect(Self.file(Self.wholeText).tokens <= BoardFilesInPlay.wholeFileTokens)
        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        #expect(system.contains(Self.wholeText), "the whole file, not the retrieved snippet")
        #expect(!system.contains("ring buffer snippet"))
    }

    @Test("an edited file in play is resent at its new version on the next turn")
    func editedFileIsResent() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text", "anthropic-text"])
        let retriever = FileRetriever()
        let (rig, llm) = await Self.rig(sender: sender, retriever: retriever as any BoardRetrieving,
                                        speculative: true)
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question))
        await rig.settle()
        await retriever.edit(Self.editedText)
        await rig.pipeline.push(NonBlockingRetrievalTests.request("and who reads it"))
        await rig.settle()
        try #require(sender.requests.count == 2)
        #expect(try BoardEvidenceTests.systemText(sender.requests[0]).contains(Self.wholeText))
        let second = try BoardEvidenceTests.systemText(sender.requests[1])
        #expect(second.contains(Self.editedText), "the file in play is read again and sent as edited")
        #expect(!second.contains(Self.wholeText))
    }

    // MARK: - 3. Jev's per-file scoring after the reply

    @Test("the turn's Jev call carries no files; the file scoring runs after the reply and never holds it")
    func fileScoringDoesNotHoldReply() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text", "anthropic-text"])
        let router = FileScoringRouter()
        let retriever = FileRetriever()
        let (rig, llm) = await Self.rig(sender: sender, router: router, retriever: retriever, speculative: true)
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle(); await llm.prefetch?.settled()

        let turn = Task { await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question)) }
        #expect(await waitUntil(5) { await router.holding }, "the file scoring was asked")
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") },
                "the reply finished while the file scoring was still held")
        await turn.value
        #expect(await router.turnInputs.first?.filesInPlay.isEmpty == true, "the turn's Jev call asks no file question")
        let scored = await router.fileInputs.first?.filesInPlay.map(\.id)
        #expect(scored == ["doc:docs/ring.md"])

        // Below 0.3: dropped before the next turn.
        await router.release(["doc:docs/ring.md": 0.1])
        await llm.fileScoringSettled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request("what is the weather tomorrow"))
        #expect(await waitUntil(5) { sender.requests.count == 2 })
        #expect(try !BoardEvidenceTests.systemText(sender.requests[1]).contains(Self.wholeText))
    }

    @Test("an unsure file score keeps the file for one more turn")
    func unsureScoreKeepsOneTurn() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text", "anthropic-text"])
        let router = FileScoringRouter()
        let retriever = FileRetriever()
        let (rig, llm) = await Self.rig(sender: sender, router: router, retriever: retriever, speculative: true)
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question))
        #expect(await waitUntil(5) { await router.holding })
        await router.release(["doc:docs/ring.md": 0.45])
        await llm.fileScoringSettled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request("and who reads it"))
        #expect(await waitUntil(5) { sender.requests.count == 2 })
        #expect(try BoardEvidenceTests.systemText(sender.requests[1]).contains(Self.wholeText))
        if await waitUntil(5, { await router.holding }) { await router.release([:]) }
    }

    // MARK: - Owner answers

    @Test("the file-scoring call sees this turn's reply")
    func fileScoringSeesReply() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text"])
        let router = FileScoringRouter()
        let (rig, llm) = await Self.rig(sender: sender, router: router, retriever: FileRetriever(), speculative: true)
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question))
        #expect(await waitUntil(5) { await router.holding })
        let spoken = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(!spoken.isEmpty)
        #expect(await router.fileInputs.first?.reply == spoken.trimmingCharacters(in: .whitespaces), "the reply Canvas spoke")
        #expect(await router.turnInputs.first?.reply == nil, "the turn's own call runs beside the reply")
        await router.release([:])
    }

    @Test("the file-scoring state names each file and carries the reply")
    func fileScoringState() throws {
        let input = VoiceTurnRoutingInput(
            utterance: Self.question, messages: [], availableContext: "",
            filesInPlay: [.init(id: "doc:docs/ring.md", path: "docs/ring.md", title: "Ring buffer")],
            reply: "It holds four seconds.")
        let state = VoiceTurnAnswers.fileScoringState(input)
        #expect(state["voice_answer"] as? String == "It holds four seconds.")
        let files = try #require(state["files_in_play"] as? [String: Any])
        #expect((files["F00"] as? [String: Any])?["path"] as? String == "docs/ring.md")
    }

    @Test("a failed file-scoring call keeps the files in play")
    func failedScoringKeepsFiles() async throws {
        let sender = try LLMProcessorTests.ScriptedSender(fixtures: ["anthropic-text", "anthropic-text"])
        let router = FileScoringRouter(failing: true)
        let (rig, llm) = await Self.rig(sender: sender, router: router, retriever: FileRetriever(), speculative: true)
        await rig.pipeline.push(InterimTranscriptionFrame(text: Self.question))
        await rig.settle(); await llm.prefetch?.settled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request(Self.question))
        #expect(await waitUntil(5) { await router.fileInputs.count == 1 })
        await llm.fileScoringSettled()
        await rig.pipeline.push(NonBlockingRetrievalTests.request("and who reads it"))
        #expect(await waitUntil(5) { sender.requests.count == 2 })
        #expect(try BoardEvidenceTests.systemText(sender.requests[1]).contains(Self.wholeText))
    }
}
