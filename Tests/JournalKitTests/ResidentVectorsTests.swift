import Foundation
import GRDB
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import JournalKit

// The journal is in WAL mode and retrieval reads on its own connection; a board's vectors stay in memory while voice is on.

struct ResidentVectorsTests {
    static let board = BoardRetrievalTests.board

    static func temporaryJournal() throws -> (Journal, String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("resident-vectors-\(UUID().uuidString)")
        let path = directory.appendingPathComponent("journal.sqlite").path
        return (try Journal(path: path), directory.path)
    }

    // MARK: - WAL and the read connection

    @Test("a journal on disk is in WAL mode")
    func journalIsWAL() throws {
        let (journal, directory) = try Self.temporaryJournal()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let mode = try journal.queue.read { db in try String.fetchOne(db, sql: "PRAGMA journal_mode") }
        #expect(mode?.lowercased() == "wal")
    }

    @Test("a retrieval read does not wait behind a write in progress")
    func readDoesNotWaitBehindWrite() throws {
        let (journal, directory) = try Self.temporaryJournal()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try journal.upsertBoardSource(BoardRetrievalTests.source("s1", "The ring buffer holds audio."),
                                      chunks: ["The ring buffer holds audio."])
        let writing = DispatchSemaphore(value: 0)
        let writer = Thread {
            try? journal.queue.write { db in
                try db.execute(sql: "UPDATE board_chunks SET updatedAt = updatedAt + 1")
                writing.signal()
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
        writer.start()
        writing.wait()
        let clock = ContinuousClock()
        let started = clock.now
        let ids = try journal.lexicalBoardChunkIDs(boardID: Self.board, query: "ring buffer", limit: 5)
        let vectors = try journal.boardChunkVectors(boardID: Self.board, revision: "concept-1")
        let elapsed = clock.now - started
        #expect(ids.count == 1)
        #expect(vectors.ids.isEmpty)
        #expect(elapsed < .milliseconds(200), "read took \(elapsed) behind a 600 ms write")
    }

    // MARK: - The cache

    static func row(_ id: Int64, _ values: [Float]) -> (id: Int64, vector: [Float]) { (id, values) }

    @Test("rows are added, replaced and removed in place in a resident matrix")
    func cacheUpdatesInPlace() {
        let cache = BoardVectorCache()
        let loaded = cache.matrix(boardID: Self.board, revision: "r1") {
            BoardVectorMatrix(ids: [1, 2], dimension: 2, values: [1, 0, 0, 1])
        }
        #expect(loaded.ids == [1, 2])
        #expect(cache.isResident(boardID: Self.board))

        cache.upsert(boardID: Self.board, revision: "r1", rows: [Self.row(3, [0.6, 0.8]), Self.row(1, [0, 1])])
        cache.remove(boardID: Self.board, ids: [2])
        let after = cache.matrix(boardID: Self.board, revision: "r1") {
            Issue.record("a resident matrix is never reloaded")
            return .empty
        }
        let rows = Dictionary(uniqueKeysWithValues: after.ids.enumerated().map { index, id in
            (id, Array(after.values[(index * 2)..<(index * 2 + 2)]))
        })
        #expect(rows == [1: [0, 1], 3: [0.6, 0.8]])
    }

    @Test("rows for another revision or of the wrong length are ignored")
    func cacheIgnoresForeignRows() {
        let cache = BoardVectorCache()
        _ = cache.matrix(boardID: Self.board, revision: "r1") {
            BoardVectorMatrix(ids: [1], dimension: 2, values: [1, 0])
        }
        cache.upsert(boardID: Self.board, revision: "r2", rows: [Self.row(5, [0, 1])])
        cache.upsert(boardID: Self.board, revision: "r1", rows: [Self.row(6, [0, 1, 0])])
        #expect(cache.matrix(boardID: Self.board, revision: "r1") { .empty }.ids == [1])
    }

    @Test("a change that arrives while the matrix is loading is applied to it")
    func changesDuringLoadAreKept() {
        let cache = BoardVectorCache()
        let loaded = cache.matrix(boardID: Self.board, revision: "r1") {
            // The indexer writes while the load is reading.
            cache.upsert(boardID: Self.board, revision: "r1", rows: [Self.row(9, [0, 1])])
            cache.remove(boardID: Self.board, ids: [1])
            return BoardVectorMatrix(ids: [1, 2], dimension: 2, values: [1, 0, 1, 0])
        }
        #expect(Set(loaded.ids) == [2, 9])
        #expect(Set(cache.matrix(boardID: Self.board, revision: "r1") { .empty }.ids) == [2, 9])
    }

    @Test("release drops the board's vectors; the next query loads them again")
    func releaseDropsResidentVectors() {
        let cache = BoardVectorCache()
        _ = cache.matrix(boardID: Self.board, revision: "r1") { BoardVectorMatrix(ids: [1], dimension: 1, values: [1]) }
        cache.release(boardID: Self.board)
        #expect(!cache.isResident(boardID: Self.board))
        var loads = 0
        _ = cache.matrix(boardID: Self.board, revision: "r1") {
            loads += 1
            return BoardVectorMatrix(ids: [1], dimension: 1, values: [1])
        }
        #expect(loads == 1)
    }

    // MARK: - The index keeps the resident matrix current

    final class CountingStore: BoardChunkStore, @unchecked Sendable {
        let base: Journal
        private let lock = NSLock()
        private var loads = 0
        private var lexicalQueries = 0
        init(base: Journal) { self.base = base }
        var vectorLoads: Int { lock.lock(); defer { lock.unlock() }; return loads }
        /// How often the shared disk keyword table was queried.
        var lexicalCalls: Int { lock.lock(); defer { lock.unlock() }; return lexicalQueries }

        func upsertBoardSource(_ source: BoardRetrievalSource, chunks: [String]) throws -> Bool {
            try base.upsertBoardSource(source, chunks: chunks)
        }
        func removeBoardSources(boardID: UUID, sourceIDs: [String]) throws {
            try base.removeBoardSources(boardID: boardID, sourceIDs: sourceIDs)
        }
        func boardSourceIDs(boardID: UUID, kind: BoardSourceKind) throws -> [String] {
            try base.boardSourceIDs(boardID: boardID, kind: kind)
        }
        func boardSourceContentHash(boardID: UUID, sourceID: String) throws -> String? {
            try base.boardSourceContentHash(boardID: boardID, sourceID: sourceID)
        }
        func boardChunkIDs(boardID: UUID, sourceIDs: [String]) throws -> [Int64] {
            try base.boardChunkIDs(boardID: boardID, sourceIDs: sourceIDs)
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
            lock.lock(); lexicalQueries += 1; lock.unlock()
            return try base.lexicalBoardChunkIDs(boardID: boardID, query: query, limit: limit)
        }
        func boardChunkVectors(boardID: UUID, revision: String) throws -> BoardVectorMatrix {
            lock.lock(); loads += 1; lock.unlock()
            return try base.boardChunkVectors(boardID: boardID, revision: revision)
        }
        func boardChunks(ids: [Int64]) throws -> [BoardChunk] { try base.boardChunks(ids: ids) }
        func allBoardMemories(boardID: UUID) throws -> [BoardMemory] { try base.allBoardMemories(boardID: boardID) }
    }

    @Test("new, changed and removed sources update the resident vectors without a reload")
    func indexUpdatesResidentVectors() async throws {
        let journal = try Journal.inMemory()
        let store = CountingStore(base: journal)
        let service = BoardRetrievalService(store: store, indexEmbedder: ConceptEmbedder(),
                                            queryEmbedder: ConceptEmbedder(), trace: { _ in })
        // Only the open board is embedded.
        service.index.warm(boardID: Self.board)
        service.index.upsert(BoardRetrievalTests.source("aec", "The AEC clips syllables."))
        await service.index.drain()
        await service.voiceStarted(boardID: Self.board)
        #expect(store.vectorLoads == 1)
        let first = service.cache.matrix(boardID: Self.board, revision: "concept-1") { .empty }
        #expect(first.ids.count == 1)

        service.index.upsert(BoardRetrievalTests.source("rain", "Rain is forecast for Tuesday."))
        service.index.upsert(BoardRetrievalTests.source("aec", "The echo canceller now keeps syllables."))
        await service.index.drain()
        let second = service.cache.matrix(boardID: Self.board, revision: "concept-1") { .empty }
        let stored = try journal.boardChunkVectors(boardID: Self.board, revision: "concept-1")
        #expect(Set(second.ids) == Set(stored.ids), "the resident set is exactly what is stored")
        #expect(second.ids.count == 2)
        #expect(!second.ids.contains(first.ids[0]), "the changed source's old chunk left")

        service.index.submit(.remove(boardID: Self.board, sourceIDs: ["rain"]))
        await service.index.drain()
        let third = service.cache.matrix(boardID: Self.board, revision: "concept-1") { .empty }
        #expect(third.ids.count == 1)

        let retriever = service.retriever(boardID: Self.board, trace: { _ in })
        let passages = try await retriever.retrieve(query: "echo canceller")
        #expect(passages.first?.chunk.sourceID == "aec")
        #expect(store.vectorLoads == 1, "no query or write reloaded the vectors")

        service.voiceStopped(boardID: Self.board)
        #expect(!service.cache.isResident(boardID: Self.board))
    }
}
