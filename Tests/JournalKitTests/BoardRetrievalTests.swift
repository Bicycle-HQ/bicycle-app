import Foundation
import Testing
import Base
import Runtime
import KnowledgeBase
import GRDB
@testable import JournalKit

// The board retrieval index, over an in-memory journal and a deterministic fake embedder.

/// Maps words onto fixed concept axes, so "AEC" and "echo canceller" land together.
final class ConceptEmbedder: BoardTextEmbedding, @unchecked Sendable {
    static let concepts: [String: Int] = [
        "aec": 0, "echo": 0, "canceller": 0, "cancellation": 0,
        "weather": 2, "rain": 2, "forecast": 2,
        "budget": 3, "cost": 3, "price": 3,
        "latency": 4, "slow": 4,
    ]
    static let dimension = 8

    let revision: String
    private let lock = NSLock()
    private var ready: Bool
    private let available: Bool
    var throwOnVector = false
    private(set) var vectorCalls = 0

    init(revision: String = "concept-1", ready: Bool = true, available: Bool = true) {
        self.revision = revision
        self.ready = ready && available
        self.available = available
    }

    var isReady: Bool { lock.lock(); defer { lock.unlock() }; return ready }

    func prepare() -> Bool {
        lock.lock(); defer { lock.unlock() }
        ready = available
        return available
    }

    struct Unreadable: Error {}

    func vector(for text: String) throws -> [Float]? {
        lock.lock(); vectorCalls += 1; let fail = throwOnVector; lock.unlock()
        if fail { throw Unreadable() }
        guard available else { return nil }
        var vector = [Float](repeating: 0, count: Self.dimension)
        vector[Self.dimension - 1] = 0.05
        for word in text.lowercased().components(separatedBy: CharacterSet.letters.inverted) where !word.isEmpty {
            if let axis = Self.concepts[word] { vector[axis] += 1 }
        }
        return BoardVectorMath.normalized(vector)
    }
}

struct BoardRetrievalTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-00000000B0A7")!

    static func source(_ id: String, _ text: String, kind: BoardSourceKind = .memory,
                       title: String = "Finding", board: UUID = board,
                       recordedAt: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> BoardRetrievalSource {
        BoardRetrievalSource(boardID: board, sourceID: id, kind: kind, provenance: "https://example.com/\(id)",
                             title: title, text: text, recordedAt: recordedAt)
    }

    static func chunkCount(_ journal: Journal, board: UUID = board) throws -> Int {
        try journal.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM board_chunks WHERE boardID = ?",
                             arguments: [board.uuidString]) ?? 0
        }
    }

    static func ftsCount(_ journal: Journal) throws -> Int {
        try journal.queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM board_chunks_fts") ?? 0 }
    }

    static func sentences(_ count: Int) -> String {
        (1...count).map { "Sentence number \($0) explains one more detail about the capture path." }
            .joined(separator: " ")
    }

    // MARK: - Chunking

    @Test("long text splits into chunks no longer than the maximum, overlapping, covering every sentence")
    func chunkingBoundsAndOverlap() {
        let text = Self.sentences(40)
        let chunks = BoardChunker.standard.chunks(text)
        #expect(chunks.count >= 3)
        #expect(chunks.allSatisfy { $0.count <= 900 })
        #expect(chunks.dropLast().allSatisfy { $0.count >= 500 }, "every chunk but the last reaches the 500 floor")
        for index in 1..<chunks.count {
            let head = String(chunks[index].prefix(40))
            #expect(chunks[index - 1].contains(head), "chunk \(index) starts with the previous chunk's tail")
        }
        for number in 1...40 {
            #expect(chunks.contains { $0.contains("Sentence number \(number) explains") })
        }
    }

    @Test("a short text is one chunk; paragraphs are kept whole where they fit")
    func chunkingKeepsParagraphs() {
        #expect(BoardChunker.standard.chunks("  One short finding.  ") == ["One short finding."])
        let first = String(repeating: "Alpha paragraph words. ", count: 22).trimmingCharacters(in: .whitespaces)
        let second = String(repeating: "Beta paragraph words. ", count: 22).trimmingCharacters(in: .whitespaces)
        let chunks = BoardChunker.standard.chunks(first + "\n\n" + second)
        #expect(chunks.count == 2)
        #expect(chunks.first == first)
        #expect(chunks.last?.hasSuffix(second) == true)
    }

    // MARK: - Upsert

    @Test("the same source and hash twice writes once; a changed source replaces its chunks atomically")
    func upsertDedupesAndReplaces() throws {
        let journal = try Journal.inMemory()
        let original = Self.source("s1", "The ring buffer holds four seconds of audio.")
        #expect(try journal.upsertBoardSource(original, chunks: ["The ring buffer holds four seconds of audio."]))
        #expect(try !journal.upsertBoardSource(original, chunks: ["The ring buffer holds four seconds of audio."]))
        #expect(try Self.chunkCount(journal) == 1)
        #expect(try Self.ftsCount(journal) == 1)

        let changed = Self.source("s1", "The ring buffer now holds eight seconds.")
        #expect(try journal.upsertBoardSource(changed, chunks: ["The ring buffer now", "holds eight seconds."]))
        #expect(try Self.chunkCount(journal) == 2)
        #expect(try Self.ftsCount(journal) == 2)
        #expect(try journal.lexicalBoardChunkIDs(boardID: Self.board, query: "four", limit: 5).isEmpty)
        #expect(try journal.lexicalBoardChunkIDs(boardID: Self.board, query: "eight", limit: 5).count == 1)
    }

    @Test("a purged board loses its chunks and cannot gain new ones")
    func purgeRemovesChunks() throws {
        let journal = try Journal.inMemory()
        try journal.upsertBoardSource(Self.source("s1", "Findings about audio."), chunks: ["Findings about audio."])
        try journal.purge(boardID: Self.board, sessionID: "s")
        #expect(try Self.chunkCount(journal) == 0)
        #expect(try Self.ftsCount(journal) == 0)
        #expect(try !journal.upsertBoardSource(Self.source("s2", "Late."), chunks: ["Late."]))
        #expect(try Self.chunkCount(journal) == 0)
    }

    // MARK: - Index lifecycle

    @Test("the index embeds every chunk, and a new embedder revision re-embeds them all")
    func embedderRevisionRebuild() async throws {
        let journal = try Journal.inMemory()
        let first = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(revision: "concept-1"),
                                        trace: { _ in })
        // Only the open board is embedded.
        first.warm(boardID: Self.board)
        first.upsert(Self.source("s1", "The AEC clips syllables."))
        first.upsert(Self.source("s2", "Rain is forecast for Tuesday."))
        await first.drain()
        #expect(try journal.boardChunkVectors(boardID: Self.board, revision: "concept-1").ids.count == 2)

        let second = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(revision: "concept-2"),
                                         trace: { _ in })
        second.warm(boardID: Self.board)
        await second.drain()
        let rebuilt = try journal.boardChunkVectors(boardID: Self.board, revision: "concept-2")
        #expect(rebuilt.ids.count == 2)
        #expect(rebuilt.dimension == ConceptEmbedder.dimension)
        #expect(try journal.boardChunkVectors(boardID: Self.board, revision: "concept-1").ids.isEmpty)
    }

    @Test("creating a board indexes the findings the older memory table already holds")
    func warmBackfillsBoardMemories() async throws {
        let journal = try Journal.inMemory()
        try journal.storeBoardMemories([
            BoardMemory(source: "https://example.com/aec", title: "AEC", text: "The AEC clips syllables."),
            BoardMemory(source: "https://example.com/aec", title: "AEC delay", text: "Reference lags 40 ms."),
            BoardMemory(source: "/repo/README.md", title: "Readme", text: "Canvas is a voice board."),
        ], boardID: Self.board, runID: UUID())
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        index.create(boardID: Self.board)
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .memory)
                == ["memory:/repo/README.md", "memory:https://example.com/aec"])
        #expect(try journal.lexicalBoardChunkIDs(boardID: Self.board, query: "reference lags", limit: 5).count == 1)
    }

    // MARK: - Fusion

    static func chunk(_ id: Int64, source: String, kind: BoardSourceKind = .memory, text: String = "text",
                      recordedAt: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> BoardChunk {
        BoardChunk(id: id, boardID: board, sourceID: source, ordinal: 0, kind: kind, provenance: source,
                   title: "t\(id)", locator: "", text: text, recordedAt: recordedAt)
    }

    @Test("a chunk both lanes found outranks one lane's best; one chunk per source")
    func fusionOrderingAndDiversity() {
        let chunks: [Int64: BoardChunk] = [
            1: Self.chunk(1, source: "a"), 2: Self.chunk(2, source: "b"),
            3: Self.chunk(3, source: "c"), 4: Self.chunk(4, source: "a"),
        ]
        let fused = BoardRankFusion().fuse(lexical: [1, 2, 4], semantic: [(2, 0.9), (3, 0.8), (4, 0.7)],
                                           chunks: chunks)
        #expect(fused.first?.chunk.id == 2)
        #expect(fused.map(\.chunk.sourceID) == ["b", "a", "c"], "source a appears once, by its better chunk")
        #expect(fused.first?.lexicalRank == 2 && fused.first?.semanticRank == 1)
    }

    // No time prior: the voice model gets each file's date. The kind prior remains.
    @Test("priors break ties: a sourced finding over a working-memory line")
    func fusionPriors() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let chunks: [Int64: BoardChunk] = [
            1: Self.chunk(1, source: "wm", kind: .workingMemory, recordedAt: now),
            2: Self.chunk(2, source: "mem", kind: .memory, recordedAt: now),
        ]
        let byKind = BoardRankFusion().fuse(lexical: [1], semantic: [(2, 0.9)], chunks: chunks)
        #expect(byKind.first?.chunk.id == 2)
    }

    @Test("selection keeps at most five passages within the character budget")
    func selectionRespectsBudget() {
        let long = String(repeating: "word ", count: 160) // 800 characters
        let candidates = (1...8).map { BoardPassage(chunk: Self.chunk(Int64($0), source: "s\($0)", text: long), score: 1) }
        let chosen = BoardRankFusion.select(candidates, maxPassages: 5, maxCharacters: 1_800)
        #expect(chosen.count == 3, "800 + 800 + a 200-character tail")
        #expect(chosen.reduce(0) { $0 + $1.text.count } <= 1_800)
        let many = (1...8).map { BoardPassage(chunk: Self.chunk(Int64($0), source: "s\($0)", text: "short"), score: 1) }
        #expect(BoardRankFusion.select(many, maxPassages: 5, maxCharacters: 1_800).count == 5)
    }

    // MARK: - Retrieval

    static func indexed(_ sources: [BoardRetrievalSource], embedder: ConceptEmbedder = ConceptEmbedder())
        async throws -> (Journal, BoardVectorCache) {
        let journal = try Journal.inMemory()
        let cache = BoardVectorCache()
        let index = BoardRetrievalIndex(store: journal, embedder: embedder, cache: cache, trace: { _ in })
        // Only the open board is embedded.
        if let board = sources.first?.boardID { index.warm(boardID: board) }
        sources.forEach(index.upsert)
        await index.drain()
        return (journal, cache)
    }

    static let corpus = [
        source("aec", "The AEC clips syllables when the far-end reference lags behind the microphone.",
               title: "Capture notes"),
        source("rain", "Rain is forecast for Tuesday afternoon.", title: "Weather"),
        source("symbol", "LLMProcessor.run starts board retrieval beside the turn router.", title: "Voice path"),
        source("budget", "The monthly cost ceiling is forty dollars.", title: "Budget"),
    ]

    @Test("semantic acceptance: 'echo canceller' finds the passage that only says AEC")
    func semanticLaneFindsSynonym() async throws {
        let (journal, cache) = try await Self.indexed(Self.corpus)
        #expect(try journal.lexicalBoardChunkIDs(boardID: Self.board, query: "why does the echo canceller drop words",
                                                 limit: 5).isEmpty, "no shared word: only meaning can find it")
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: cache, trace: { _ in })
        let passages = try await retriever.retrieve(boardID: Self.board, query: "why does the echo canceller drop words")
        #expect(passages.first?.chunk.sourceID == "aec")
        #expect(passages.first?.semanticRank == 1)
    }

    @Test("an exact symbol is retrieved lexically, with no semantic lane at all")
    func lexicalLaneFindsSymbol() async throws {
        let (journal, cache) = try await Self.indexed(Self.corpus, embedder: ConceptEmbedder(available: false))
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(available: false), cache: cache,
                                       trace: { _ in })
        let passages = try await retriever.retrieve(boardID: Self.board, query: "where is LLMProcessor.run")
        #expect(passages.first?.chunk.sourceID == "symbol")
        #expect(passages.first?.lexicalRank == 1)
    }

    @Test("an embedder that throws leaves the lexical lane answering")
    func embedderFailureFailsOpenToLexical() async throws {
        let (journal, cache) = try await Self.indexed(Self.corpus)
        let broken = ConceptEmbedder()
        broken.throwOnVector = true
        let retriever = BoardRetriever(store: journal, embedder: broken, cache: cache, trace: { _ in })
        let passages = try await retriever.retrieve(boardID: Self.board, query: "monthly cost ceiling")
        #expect(passages.first?.chunk.sourceID == "budget")
    }

    @Test("a query with no words retrieves nothing")
    func emptyQueryRetrievesNothing() async throws {
        let (journal, cache) = try await Self.indexed(Self.corpus)
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: cache, trace: { _ in })
        #expect(try await retriever.retrieve(boardID: Self.board, query: " … ").isEmpty)
    }

    // MARK: - Reranking

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    static let testEndpoint = JevEndpoint(url: URL(string: "https://jev.example/v1/systemone")!,
                                          model: "jev-latest", token: "secret")

    @Test("with the setting off the reranker is the identity and Jev is never built or called")
    func jevNeverCalledWhenOff() async throws {
        let built = Counter()
        let called = Counter()
        let jev: () -> any BoardReranking = {
            built.increment()
            return JevBoardReranker(endpoint: { Self.testEndpoint }, transport: { request in
                called.increment()
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
            })
        }
        let reranker = BoardRetrievalSettings().reranker(jev: jev())
        #expect(reranker is IdentityBoardReranker)

        let (journal, cache) = try await Self.indexed(Self.corpus)
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: cache,
                                       reranker: reranker, trace: { _ in })
        _ = try await retriever.retrieve(boardID: Self.board, query: "echo canceller cost")
        #expect(built.count == 0)
        #expect(called.count == 0)
    }

    struct StallingReranker: BoardReranking {
        func rerank(query: String, candidates: [BoardPassage]) async throws -> [BoardPassage] {
            usleep(2_000_000) // ignores cancellation, like a stuck socket
            return candidates.reversed()
        }
    }

    @Test("a reranker that overruns its budget leaves the fused order unchanged, on time")
    func rerankTimeoutFallsBackToFusedOrder() async throws {
        let candidates = (1...3).map { BoardPassage(chunk: Self.chunk(Int64($0), source: "s\($0)"), score: 1) }
        let reranker = BudgetedBoardReranker(StallingReranker(), budget: .milliseconds(50))
        let clock = ContinuousClock()
        let started = clock.now
        let result = try await reranker.rerank(query: "q", candidates: candidates)
        #expect(clock.now - started < .milliseconds(1_000))
        #expect(result.map(\.chunk.id) == [1, 2, 3])
    }

    @Test("Jev rerank: reference wire shape, probability order, and the relevance floor")
    func jevWireShapeAndFloor() async throws {
        final class Captured: @unchecked Sendable { var request: URLRequest? }
        let captured = Captured()
        let jev = JevBoardReranker(endpoint: { Self.testEndpoint }, transport: { request in
            captured.request = request
            let body = #"{"answers":{"D00":{"noul":0.12},"D01":{"noul":0.93},"D02":{"noul":0.55}}}"#
            return (Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let candidates = (0..<3).map {
            BoardPassage(chunk: Self.chunk(Int64($0), source: "s\($0)", text: "passage \($0)"), score: 1)
        }
        let reranked = try await jev.rerank(query: "why", candidates: candidates)
        #expect(reranked.map(\.chunk.id) == [1, 2, 0])
        #expect(reranked.first?.relevance == 0.93)

        let request = try #require(captured.request)
        #expect(request.url == Self.testEndpoint.url)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        let data = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "jev-latest")
        let state = try #require(body["state"] as? [String: Any])
        #expect(state["query"] as? String == "why")
        let documents = try #require(state["documents"] as? [String: [String: String]])
        #expect(documents["D01"] == ["title": "t1", "text": "passage 1"])
        let questions = try #require(body["questions"] as? [String: [String: Any]])
        #expect(questions["D02"]?["type"] as? String == "noul")
        #expect((questions["D02"]?["instructions"] as? String)?.contains("documents.D02") == true)

        let floored = BudgetedBoardReranker(jev, budget: .seconds(2), relevanceFloor: 0.5)
        #expect(try await floored.rerank(query: "why", candidates: candidates).map(\.chunk.id) == [1, 2])
    }

    // The reranker posts to the Decision making route with its model, and a bearer only when the route has a key.
    final class CapturedRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: URLRequest?
        var request: URLRequest? { lock.lock(); defer { lock.unlock() }; return stored }
        private func record(_ request: URLRequest) { lock.lock(); stored = request; lock.unlock() }
        func transport(_ request: URLRequest) async throws -> (Data, URLResponse) {
            record(request)
            let body = #"{"answers":{"D00":{"noul":0.2},"D01":{"noul":0.9}}}"#
            return (Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test("Bicycle Cloud: the rerank goes to Bicycle Cloud's System One with no Authorization header")
    func jevBicycleRouteWithoutToken() async throws {
        let captured = CapturedRequest()
        let endpoint = try #require(SystemOneRoute.resolve(route: .bicycleCloud, customEndpoint: "",
                                                           customModel: "", customKey: nil))
        let jev = JevBoardReranker(endpoint: { endpoint }, transport: captured.transport)
        let candidates = (0..<2).map { BoardPassage(chunk: Self.chunk(Int64($0), source: "s\($0)"), score: 1) }
        let reranked = try await jev.rerank(query: "why", candidates: candidates)
        #expect(reranked.map(\.chunk.id) == [1, 0])
        let request = try #require(captured.request)
        #expect(request.url?.absoluteString == FastMode.systemOneURL)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("own endpoint: the rerank goes to the saved URL with the saved model and the key as bearer")
    func jevOwnEndpointRoute() async throws {
        let captured = CapturedRequest()
        let endpoint = try #require(SystemOneRoute.resolve(
            route: .ownEndpoint, customEndpoint: "https://jev.mine.example/v1/systemone",
            customModel: "my-jev", customKey: " secret "))
        let jev = JevBoardReranker(endpoint: { endpoint }, transport: captured.transport)
        let candidates = (0..<2).map { BoardPassage(chunk: Self.chunk(Int64($0), source: "s\($0)"), score: 1) }
        _ = try await jev.rerank(query: "why", candidates: candidates)
        let request = try #require(captured.request)
        #expect(request.url?.absoluteString == "https://jev.mine.example/v1/systemone")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["model"] as? String == "my-jev")
    }

    @Test("a failed Jev rerank leaves the fused order under the budgeted wrapper")
    func jevFailureFallsBack() async throws {
        let jev = JevBoardReranker(endpoint: { Self.testEndpoint }, transport: { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        })
        let candidates = (1...2).map { BoardPassage(chunk: Self.chunk(Int64($0), source: "s\($0)"), score: 1) }
        await #expect(throws: JevBoardReranker.Failure.badStatus(500)) {
            _ = try await jev.rerank(query: "q", candidates: candidates)
        }
        let budgeted = BudgetedBoardReranker(jev, budget: .milliseconds(250))
        #expect(try await budgeted.rerank(query: "q", candidates: candidates).map(\.chunk.id) == [1, 2])
    }

    @Test("settings round-trip through rows, clamped")
    func settingsRows() {
        let settings = BoardRetrievalSettings(rerankMode: .jev, jevRerankBudgetMilliseconds: 10,
                                              jevRelevanceFloor: 0.2)
        #expect(settings.jevRerankBudgetMilliseconds == 50)
        #expect(BoardRetrievalSettings(rows: settings.rows) == settings)
        #expect(BoardRetrievalSettings(rows: [:]) == BoardRetrievalSettings())
        #expect(!BoardRetrievalSettings().jevRerankEnabled)
    }
}
