import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import JournalKit

// Every retrieval logs one timing line, with the store and embedder waits from the task-local probe.

struct RetrievalTimingTests {
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    /// Adds a fixed wait to every lexical read.
    struct WaitingStore: BoardChunkStore {
        let base: Journal
        let wait: Duration

        func upsertBoardSource(_ source: BoardRetrievalSource, chunks: [String]) throws -> Bool {
            try base.upsertBoardSource(source, chunks: chunks)
        }
        func removeBoardSources(boardID: UUID, sourceIDs: [String]) throws {
            try base.removeBoardSources(boardID: boardID, sourceIDs: sourceIDs)
        }
        func boardSourceIDs(boardID: UUID, kind: BoardSourceKind) throws -> [String] {
            try base.boardSourceIDs(boardID: boardID, kind: kind)
        }
        func boardChunksNeedingEmbedding(preferring boardID: UUID?, revision: String, limit: Int,
                                         documentsFirst: Bool) throws -> [BoardChunk] {
            try base.boardChunksNeedingEmbedding(preferring: boardID, revision: revision, limit: limit,
                                                 documentsFirst: documentsFirst)
        }
        func storeBoardChunkEmbedding(chunkID: Int64, revision: String, vector: [Float]) throws {
            try base.storeBoardChunkEmbedding(chunkID: chunkID, revision: revision, vector: vector)
        }
        func lexicalBoardChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64] {
            BoardRetrievalProbe.current?.addWait(wait)
            return try base.lexicalBoardChunkIDs(boardID: boardID, query: query, limit: limit)
        }
        func boardChunkVectors(boardID: UUID, revision: String) throws -> BoardVectorMatrix {
            try base.boardChunkVectors(boardID: boardID, revision: revision)
        }
        func boardChunks(ids: [Int64]) throws -> [BoardChunk] { try base.boardChunks(ids: ids) }
        func allBoardMemories(boardID: UUID) throws -> [BoardMemory] { try base.allBoardMemories(boardID: boardID) }
    }

    static let keys = ["wait=", "fts=", "embed=", "vectors=", "scan=", "fuse=", "total="]

    @Test("every retrieval logs exactly one timing line naming each step")
    func oneTimingLinePerRetrieval() async throws {
        let (journal, cache) = try await BoardRetrievalTests.indexed(BoardRetrievalTests.corpus)
        let lines = Lines()
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: cache,
                                       trace: lines.append)
        let passages = try await retriever.retrieve(boardID: BoardRetrievalTests.board,
                                                    query: "why does the echo canceller drop words")
        let timing = lines.all.filter { $0.hasPrefix(BoardRetrievalTiming.linePrefix) }
        #expect(timing.count == 1)
        let line = try #require(timing.first)
        for key in Self.keys { #expect(line.contains(key), "missing \(key) in \(line)") }
        #expect(line.contains("passages=\(passages.count)"))
    }

    @Test("keyword search can be disabled while vector retrieval remains active")
    func vectorOnlySkipsFTS() async throws {
        let (journal, cache) = try await BoardRetrievalTests.indexed(BoardRetrievalTests.corpus)
        var options = BoardRetrievalOptions()
        options.keywordSearchEnabled = false
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: cache,
                                       options: options, trace: { _ in })
        let (passages, timing) = try await retriever.retrieveTimed(
            boardID: BoardRetrievalTests.board, query: "monthly cost ceiling", maxPassages: 5)
        #expect(timing.fts == .zero)
        #expect(timing.vectorCount > 0)
        #expect(!passages.isEmpty)
        #expect(passages.allSatisfy { $0.lexicalRank == nil })
    }

    @Test("a query with no words still logs its timing line")
    func emptyQueryLogsTiming() async throws {
        let (journal, cache) = try await BoardRetrievalTests.indexed(BoardRetrievalTests.corpus)
        let lines = Lines()
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: cache,
                                       trace: lines.append)
        _ = try await retriever.retrieve(boardID: BoardRetrievalTests.board, query: " … ")
        #expect(lines.all.filter { $0.hasPrefix(BoardRetrievalTiming.linePrefix) }.count == 1)
    }

    @Test("the timed call returns the steps; a store's reported wait lands in wait and fts")
    func storeWaitReachesTiming() async throws {
        let (journal, cache) = try await BoardRetrievalTests.indexed(BoardRetrievalTests.corpus)
        let store = WaitingStore(base: journal, wait: .milliseconds(40))
        let retriever = BoardRetriever(store: store, embedder: ConceptEmbedder(), cache: cache, trace: { _ in })
        let (passages, timing) = try await retriever.retrieveTimed(
            boardID: BoardRetrievalTests.board, query: "monthly cost ceiling", maxPassages: 5)
        #expect(passages.first?.chunk.sourceID == "budget")
        #expect(timing.wait >= .milliseconds(40))
        #expect(timing.passages == passages.count)
        #expect(timing.total > .zero)
        #expect(timing.total >= timing.fuse)
        #expect(timing.vectorCount == 4, "every corpus chunk has a vector and the scan read them all")
    }

    @Test("the board benchmark is off unless its journal copy is named")
    func benchmarkIsOptIn() {
        #expect(BoardBenchmarkConfig(environment: [:]) == nil)
        let config = BoardBenchmarkConfig(environment: [
            "CANVAS_RETRIEVAL_BENCH_JOURNAL": "/tmp/copy.sqlite",
            "CANVAS_RETRIEVAL_BENCH_BOARD": "4DF492BB-DC33-46BD-AB10-4F6A4E579596",
        ])
        #expect(config?.journalPath == "/tmp/copy.sqlite")
        #expect(config?.boardID == UUID(uuidString: "4DF492BB-DC33-46BD-AB10-4F6A4E579596"))
        #expect(config?.embedders == ["granite"])
    }

    @Test("the benchmark refuses the owner's live journal")
    func benchmarkRefusesLiveJournal() {
        let live = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".canvas-mac/journal.sqlite").path
        #expect(BoardBenchmarkConfig(environment: [
            "CANVAS_RETRIEVAL_BENCH_JOURNAL": live,
            "CANVAS_RETRIEVAL_BENCH_BOARD": "4DF492BB-DC33-46BD-AB10-4F6A4E579596",
        ]) == nil)
    }
}
