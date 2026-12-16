import Foundation
import Testing
@testable import KnowledgeBase
@testable import JournalKit

// Retrieval latency: an in-memory per-board keyword index, a warm-up query embed, and a size-k heap for the vector scan.

struct BoardRetrievalLatencyTests {
    static let board = BoardRetrievalTests.board
    static let otherBoard = UUID(uuidString: "00000000-0000-0000-0000-00000000B0B8")!

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    /// Sources that share words in different amounts, so BM25 has an order to get right.
    static func corpus(board: UUID = board) -> [BoardRetrievalSource] {
        [
            BoardRetrievalTests.source("capture", "The capture path clips audio when the echo canceller lags.",
                                       title: "Capture audio notes", board: board),
            BoardRetrievalTests.source("buffer", "The ring buffer holds four seconds of audio audio audio.",
                                       title: "Buffer", board: board),
            BoardRetrievalTests.source("router", "The turn router reads the transcript before retrieval.",
                                       title: "Router", board: board),
            BoardRetrievalTests.source("budget", "The monthly cost ceiling for audio transcription is forty dollars.",
                                       title: "Budget", board: board),
            BoardRetrievalTests.source("latency", "Retrieval latency on the voice path must stay under budget.",
                                       title: "Latency and audio", board: board),
        ]
    }

    static let queries = [
        "why does the audio clip", "ring buffer audio", "retrieval budget", "turn router transcript",
        "monthly cost", "echo canceller capture path latency",
    ]

    static func service(_ journal: Journal, lines: Lines = Lines(),
                        queryEmbedder: ConceptEmbedder = ConceptEmbedder()) -> BoardRetrievalService {
        BoardRetrievalService(store: journal, indexEmbedder: ConceptEmbedder(), queryEmbedder: queryEmbedder,
                              lexicalCache: BoardLexicalMemoryIndex(journal: journal, trace: lines.append),
                              trace: lines.append)
    }

    // MARK: - 1. The heap

    /// Reference algorithm: collect every row at or above `minimum`, sort, take `k`.
    private static func oracleNearest(_ query: [Float], in matrix: BoardVectorMatrix, k: Int,
                                      minimum: Float) -> [(id: Int64, similarity: Float)] {
        let rows = matrix.ids.count
        guard k > 0, rows > 0, matrix.dimension == query.count,
              matrix.values.count == rows * matrix.dimension else { return [] }
        var hits: [(id: Int64, similarity: Float)] = []
        for row in 0..<rows {
            var score: Float = 0
            for column in 0..<matrix.dimension {
                score += matrix.values[row * matrix.dimension + column] * query[column]
            }
            if score >= minimum { hits.append((matrix.ids[row], score)) }
        }
        hits.sort { $0.similarity != $1.similarity ? $0.similarity > $1.similarity : $0.id < $1.id }
        return Array(hits.prefix(k))
    }

    /// A deterministic generator, so a failure reproduces.
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test("the heap top-k returns exactly the old collect-sort-prefix result, ties and minimum included")
    func heapMatchesOracle() {
        var random = SplitMix(state: 209)
        for trial in 0..<200 {
            let dimension = Int.random(in: 1...6, using: &random)
            let rows = Int.random(in: 0...120, using: &random)
            // Values from a small set, so many rows score exactly the same.
            let palette: [Float] = [-1, -0.5, 0, 0.25, 0.5, 1]
            let values = (0..<(rows * dimension)).map { _ in palette.randomElement(using: &random)! }
            var ids = Array(Int64(1)...Int64(max(rows, 1) * 3)).shuffled(using: &random)
            ids = Array(ids.prefix(rows))
            let matrix = BoardVectorMatrix(ids: ids, dimension: dimension, values: values)
            let query = (0..<dimension).map { _ in palette.randomElement(using: &random)! }
            let k = [1, 3, 20, 200].randomElement(using: &random)!
            let minimum: Float = [-1, 0, 0.25, 0.5].randomElement(using: &random)!
            let expected = Self.oracleNearest(query, in: matrix, k: k, minimum: minimum)
            let actual = BoardVectorMath.nearest(query, in: matrix, k: k, minimum: minimum)
            #expect(actual.map(\.id) == expected.map(\.id), "trial \(trial): ids or order differ")
            #expect(actual.map(\.similarity) == expected.map(\.similarity), "trial \(trial): scores differ")
        }
    }

    // MARK: - 2. and 3. The in-memory index answers as the disk one does

    @Test("on one board the in-memory index returns the disk query's ids in the disk query's order")
    func memoryMatchesDiskOnOneBoard() async throws {
        let journal = try Journal.inMemory()
        let service = Self.service(journal)
        Self.corpus().forEach(service.index.upsert)
        await service.index.drain()
        let memory = BoardLexicalMemoryIndex(journal: journal, trace: { _ in })
        memory.preload(boardID: Self.board)
        for query in Self.queries {
            let disk = try journal.lexicalBoardChunkIDs(boardID: Self.board, query: query, limit: 20)
            let fromMemory = try memory.lexicalChunkIDs(boardID: Self.board, query: query, limit: 20)
            #expect(!disk.isEmpty, "the fixture must match '\(query)'")
            #expect(fromMemory == disk, "'\(query)'")
        }
        #expect(try memory.lexicalChunkIDs(boardID: Self.otherBoard, query: "audio", limit: 20) == nil,
                "a board that was never built has no in-memory answer")
    }

    @Test("board A's in-memory index never returns board B's chunks")
    func memoryIndexIsPerBoard() async throws {
        let journal = try Journal.inMemory()
        let service = Self.service(journal)
        (Self.corpus() + Self.corpus(board: Self.otherBoard)).forEach(service.index.upsert)
        await service.index.drain()
        let memory = BoardLexicalMemoryIndex(journal: journal, trace: { _ in })
        memory.preload(boardID: Self.board)
        let boardB = Set(try journal.boardChunkIDs(boardID: Self.otherBoard,
                                                   sourceIDs: Self.corpus().map(\.sourceID)))
        #expect(!boardB.isEmpty)
        for query in Self.queries {
            let ids = try #require(try memory.lexicalChunkIDs(boardID: Self.board, query: query, limit: 20))
            #expect(!ids.isEmpty)
            #expect(Set(ids).isDisjoint(with: boardB), "'\(query)' returned board B's chunks")
        }
    }

    // MARK: - 4. Write-through

    @Test("upserting and removing a source updates the in-memory index without a rebuild")
    func writeThroughWithoutRebuild() async throws {
        let journal = try Journal.inMemory()
        let lines = Lines()
        let service = Self.service(journal, lines: lines)
        let lexical = try #require(service.lexicalCache)
        // Testing describes captured values on failure; the index is too deep to describe.
        let resident: (UUID) -> Bool = { lexical.isResident(boardID: $0) }
        Self.corpus().forEach(service.index.upsert)
        await service.index.drain()
        service.warm(boardID: Self.board)
        await service.index.drain()
        #expect(resident(Self.board))

        service.index.upsert(BoardRetrievalTests.source("zebra", "A zebra crossing appears in the notes."))
        await service.index.drain()
        let zebra = try lexical.lexicalChunkIDs(boardID: Self.board, query: "zebra", limit: 20)
        let added = try #require(zebra)
        let addedOnDisk = try journal.lexicalBoardChunkIDs(boardID: Self.board, query: "zebra", limit: 20)
        #expect(added == addedOnDisk)
        #expect(added.count == 1)

        service.index.upsert(BoardRetrievalTests.source("zebra", "The crossing is now painted as a pelican."))
        await service.index.drain()
        #expect(try lexical.lexicalChunkIDs(boardID: Self.board, query: "zebra", limit: 20) == [])
        #expect(try lexical.lexicalChunkIDs(boardID: Self.board, query: "pelican", limit: 20)?.count == 1)

        service.index.submit(.remove(boardID: Self.board, sourceIDs: ["zebra", "buffer"]))
        await service.index.drain()
        #expect(try lexical.lexicalChunkIDs(boardID: Self.board, query: "pelican", limit: 20) == [])
        let bufferInMemory = try lexical.lexicalChunkIDs(boardID: Self.board, query: "ring buffer", limit: 20)
        let bufferOnDisk = try journal.lexicalBoardChunkIDs(boardID: Self.board, query: "ring buffer", limit: 20)
        #expect(bufferInMemory == bufferOnDisk)

        #expect(lines.all.filter { $0.contains("keyword index built") }.count == 1, "built once, never rebuilt")
        service.voiceStopped(boardID: Self.board)
        #expect(resident(Self.board), "VOI-212: a conversation ending keeps the board's index")
        service.leaveOpenBoard()
        #expect(!resident(Self.board), "VOI-212: leaving the board discards it")
    }

    // MARK: - 5. Built when the board opens; no disk fallback

    /// A keyword index whose every query throws.
    final class ThrowingLexicalCache: BoardLexicalCaching, @unchecked Sendable {
        struct Broken: Error {}
        func preload(boardID: UUID) {}
        func isResident(boardID: UUID) -> Bool { true }
        func tracksChanges(boardID: UUID) -> Bool { false }
        func upsert(boardID: UUID, chunks: [BoardChunk]) {}
        func remove(boardID: UUID, ids: [Int64]) {}
        func release(boardID: UUID) {}
        func invalidate(boardID: UUID) {}
        func lexicalChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64]? { throw Broken() }
    }

    static func countingService(_ store: ResidentVectorsTests.CountingStore, journal: Journal,
                                lines: Lines) -> BoardRetrievalService {
        BoardRetrievalService(store: store, indexEmbedder: ConceptEmbedder(), queryEmbedder: ConceptEmbedder(),
                              lexicalCache: BoardLexicalMemoryIndex(journal: journal, trace: lines.append),
                              trace: lines.append)
    }

    @Test("after the board is warmed the lane answers from memory with no voice start; another board discards it")
    func warmBuildsKeywordIndex() async throws {
        let journal = try Journal.inMemory()
        let store = ResidentVectorsTests.CountingStore(base: journal)
        let lines = Lines()
        let service = Self.countingService(store, journal: journal, lines: lines)
        let lexical = try #require(service.lexicalCache)
        // Testing describes captured values on failure; the index is too deep to describe.
        let resident: (UUID) -> Bool = { lexical.isResident(boardID: $0) }
        (Self.corpus() + Self.corpus(board: Self.otherBoard)).forEach(service.index.upsert)
        await service.index.drain()

        service.warm(boardID: Self.board)
        await service.index.drain()
        #expect(resident(Self.board))
        let retriever = BoardRetriever(store: store, embedder: ConceptEmbedder(available: false),
                                       cache: service.cache, lexicalCache: service.lexicalCache,
                                       trace: lines.append)
        let answer = try await retriever.retrieveTimed(boardID: Self.board, query: "ring buffer audio",
                                                       maxPassages: 5)
        #expect(answer.timing.ftsSource == .memory)
        #expect(answer.timing.line.contains("fts_source=memory"))
        #expect(answer.passages.first?.chunk.sourceID == "buffer")
        #expect(store.lexicalCalls == 0, "the shared disk table is never queried")

        service.warm(boardID: Self.otherBoard)
        await service.index.drain()
        #expect(!resident(Self.board), "only the open board's index is kept")
        #expect(resident(Self.otherBoard))
    }

    @Test("before the index is built, or when its query throws, the lane is off and the disk is never read")
    func laneOffWithoutIndex() async throws {
        let journal = try Journal.inMemory()
        let store = ResidentVectorsTests.CountingStore(base: journal)
        let lines = Lines()
        let service = Self.countingService(store, journal: journal, lines: lines)
        // Only the open board is embedded; a second index with the board open writes the vectors, so this keyword index is never built.
        let seeding = Self.service(journal)
        seeding.index.warm(boardID: Self.board)
        Self.corpus().forEach(seeding.index.upsert)
        await seeding.index.drain()
        let queryEmbedder = ConceptEmbedder()
        let query = "monthly budget cost"

        let unbuilt = BoardRetriever(store: store, embedder: queryEmbedder, cache: service.cache,
                                     lexicalCache: service.lexicalCache, trace: lines.append)
        let before = try await unbuilt.retrieveTimed(boardID: Self.board, query: query, maxPassages: 5)
        #expect(before.timing.ftsSource == .off)
        #expect(before.timing.line.contains("fts_source=off"))
        #expect(before.passages.first?.chunk.sourceID == "budget", "the vector lane answers alone")

        let broken = BoardRetriever(store: store, embedder: queryEmbedder, cache: service.cache,
                                    lexicalCache: ThrowingLexicalCache(), trace: lines.append)
        let failed = try await broken.retrieveTimed(boardID: Self.board, query: query, maxPassages: 5)
        #expect(failed.timing.ftsSource == .off)
        #expect(failed.passages.first?.chunk.sourceID == "budget")

        #expect(store.lexicalCalls == 0, "no disk fallback")
        #expect(lines.all.filter { $0.contains("keyword lane off") }.count == 2, "one line per query")
    }

    @Test("progress reports the keyword index pending until its build finishes, and that holds Talk")
    func progressHoldsTalkForKeywordIndex() async throws {
        let journal = try Journal.inMemory()
        let service = Self.service(journal)
        Self.corpus().forEach(service.index.upsert)
        await service.index.drain()
        let reports = ProgressReports()
        service.index.onProgress = { boardID, progress in
            if boardID == Self.board { reports.append(progress) }
        }

        service.warm(boardID: Self.board)
        await service.index.drain()
        let pending = try #require(reports.all.first { $0.keywordIndexPending }, "a pending report while it builds")
        #expect(pending.line?.hasPrefix("Loading knowledge base") == true)
        #expect(BoardContextState.combined(memory: .ready, index: pending) == .loading)
        let last = try #require(reports.all.last)
        #expect(!last.keywordIndexPending)
        #expect(service.lexicalCache?.isResident(boardID: Self.board) == true)
        #expect(BoardContextState.combined(memory: .ready, index: last) == .ready)
    }

    @Test("with the embedder held, warming a board that has chunks still builds its keyword index")
    func keywordIndexBuildsWhileEmbedderHeld() async throws {
        let journal = try Journal.inMemory()
        let seeding = Self.service(journal)
        Self.corpus().forEach(seeding.index.upsert)
        await seeding.index.drain()

        let lines = Lines()
        let service = BoardRetrievalService(
            store: journal, indexEmbedder: ConceptEmbedder(available: false),
            queryEmbedder: ConceptEmbedder(available: false),
            lexicalCache: BoardLexicalMemoryIndex(journal: journal, trace: lines.append),
            waitsForEmbedder: true, trace: lines.append)
        let reports = ProgressReports()
        service.index.onProgress = { boardID, progress in
            if boardID == Self.board { reports.append(progress) }
        }
        service.warm(boardID: Self.board)
        let lexical = try #require(service.lexicalCache)
        let resident: (UUID) -> Bool = { lexical.isResident(boardID: $0) }
        for _ in 0..<100 where !resident(Self.board) || reports.all.last?.keywordIndexPending != false {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(resident(Self.board), "built from the journal's rows while the embedder is held")
        #expect(reports.all.last?.keywordIndexPending == false, "the Talk gate clears")

        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(available: false),
                                       cache: service.cache, lexicalCache: service.lexicalCache,
                                       trace: lines.append)
        let answer = try await retriever.retrieveTimed(boardID: Self.board, query: "ring buffer audio",
                                                       maxPassages: 5)
        #expect(answer.timing.ftsSource == .memory)
        #expect(answer.passages.first?.chunk.sourceID == "buffer")
    }

    final class ProgressReports: @unchecked Sendable {
        private let lock = NSLock()
        private var reports: [BoardEmbeddingProgress] = []
        func append(_ report: BoardEmbeddingProgress) { lock.lock(); reports.append(report); lock.unlock() }
        var all: [BoardEmbeddingProgress] { lock.lock(); defer { lock.unlock() }; return reports }
    }

    // MARK: - 6. The query embedder's warm-up

    @Test("voice start embeds one throwaway phrase with the query embedder, once, and logs it")
    func voiceStartWarmsQueryEmbedder() async throws {
        let journal = try Journal.inMemory()
        let lines = Lines()
        let queryEmbedder = ConceptEmbedder()
        let service = Self.service(journal, lines: lines, queryEmbedder: queryEmbedder)
        await service.voiceStarted(boardID: Self.board)
        #expect(queryEmbedder.vectorCalls == 1)
        await service.voiceStarted(boardID: Self.board)
        #expect(queryEmbedder.vectorCalls == 1, "the warm-up runs once")
        #expect(lines.all.filter { $0.contains("query embedder warm") }.count == 1)
    }
}
