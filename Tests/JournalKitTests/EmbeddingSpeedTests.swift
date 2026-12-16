import Foundation
import GRDB
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import JournalKit

// Embedding is batched, one transaction per batch, reused for identical text; the board shows indexing progress.

struct EmbeddingSpeedTests {
    static let board = BoardRetrievalTests.board
    static let other = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!

    /// Records every call; embeds like `ConceptEmbedder`.
    final class BatchEmbedder: BoardTextEmbedding, @unchecked Sendable {
        let base = ConceptEmbedder()
        private let lock = NSLock()
        private var batchSizes: [Int] = []
        private var texts: [String] = []
        private var singles = 0
        var revision: String { base.revision }
        var isReady: Bool { true }
        func prepare() -> Bool { true }
        func vector(for text: String) throws -> [Float]? {
            lock.withLock { singles += 1 }
            return try base.vector(for: text)
        }
        func vectors(for texts: [String]) throws -> [[Float]?] {
            lock.withLock { batchSizes.append(texts.count); self.texts += texts }
            return try texts.map { try base.vector(for: $0) }
        }
        var batches: [Int] { lock.withLock { batchSizes } }
        var embedded: [String] { lock.withLock { texts } }
        var singleCalls: Int { lock.withLock { singles } }
    }

    /// Counts the index's embedding writes.
    final class WriteCountingStore: BoardChunkStore, @unchecked Sendable {
        let base: Journal
        private let lock = NSLock()
        private var batchWrites = 0
        private var singleWrites = 0
        init(base: Journal) { self.base = base }
        var batched: Int { lock.withLock { batchWrites } }
        var singles: Int { lock.withLock { singleWrites } }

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
            lock.withLock { singleWrites += 1 }
            try base.storeBoardChunkEmbedding(chunkID: chunkID, revision: revision, vector: vector)
        }
        func storeBoardChunkEmbeddings(_ rows: [BoardChunkEmbedding], revision: String) throws {
            lock.withLock { batchWrites += 1 }
            try base.storeBoardChunkEmbeddings(rows, revision: revision)
        }
        func boardVectors(forEmbeddingKeys keys: [String], revision: String) throws -> [String: [Float]] {
            try base.boardVectors(forEmbeddingKeys: keys, revision: revision)
        }
        func lexicalBoardChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64] {
            try base.lexicalBoardChunkIDs(boardID: boardID, query: query, limit: limit)
        }
        func boardChunkVectors(boardID: UUID, revision: String) throws -> BoardVectorMatrix {
            try base.boardChunkVectors(boardID: boardID, revision: revision)
        }
        func boardChunks(ids: [Int64]) throws -> [BoardChunk] { try base.boardChunks(ids: ids) }
        func allBoardMemories(boardID: UUID) throws -> [BoardMemory] { try base.allBoardMemories(boardID: boardID) }
    }

    static func sources(_ count: Int, board: UUID = board, kind: BoardSourceKind = .memory,
                        prefix: String = "s") -> [BoardRetrievalSource] {
        (0..<count).map {
            BoardRetrievalSource(boardID: board, sourceID: "\(prefix)\($0)", kind: kind, provenance: "p\($0)",
                                 title: "", locator: kind == .doc ? "docs/notes-\($0).md" : "",
                                 text: "Finding number \($0) about the echo canceller.")
        }
    }

    // MARK: - Batches

    @Test("chunks are embedded in batches, each written in one call")
    func batchedEmbedAndWrite() async throws {
        let journal = try Journal.inMemory()
        let store = WriteCountingStore(base: journal)
        let embedder = BatchEmbedder()
        let index = BoardRetrievalIndex(store: store, embedder: embedder, embedBatchSize: 32, trace: { _ in })
        // Only the open board is embedded.
        index.warm(boardID: Self.board)
        Self.sources(40).forEach(index.upsert)
        await index.drain()
        #expect(embedder.batches == [32, 8])
        #expect(embedder.singleCalls == 0)
        #expect(store.batched == 2)
        #expect(store.singles == 0)
        #expect(try journal.boardChunkVectors(boardID: Self.board, revision: embedder.revision).ids.count == 40)
    }

    // MARK: - Reuse

    @Test("a chunk whose text was embedded before reuses that vector, on any board")
    func identicalTextIsEmbeddedOnce() async throws {
        let journal = try Journal.inMemory()
        let embedder = BatchEmbedder()
        let index = BoardRetrievalIndex(store: journal, embedder: embedder, embedBatchSize: 32, trace: { _ in })
        // Only the open board is embedded.
        index.warm(boardID: Self.board)
        Self.sources(5).forEach(index.upsert)
        await index.drain()
        #expect(embedder.embedded.count == 5)

        // The same five texts on another, opened board, plus a duplicate within a batch.
        index.warm(boardID: Self.other)
        Self.sources(5, board: Self.other).forEach(index.upsert)
        index.upsert(BoardRetrievalSource(boardID: Self.other, sourceID: "dup", kind: .memory, provenance: "d",
                                          title: "", text: "A new finding about latency."))
        index.upsert(BoardRetrievalSource(boardID: Self.other, sourceID: "dup2", kind: .memory, provenance: "d2",
                                          title: "", text: "A new finding about latency."))
        await index.drain()
        #expect(embedder.embedded.count == 6, "only the one new text was embedded: \(embedder.embedded)")
        let second = try journal.boardChunkVectors(boardID: Self.other, revision: embedder.revision)
        #expect(second.ids.count == 7, "every chunk on the second board has a vector")
    }

    // MARK: - L2 first

    // The open board's project documents embed first, since Talk waits for them, then the rest of its L2.
    @Test("old rule L2 first → new rule: the preferred board's documents are handed out first, the wiki first among them")
    func documentsFirst() throws {
        let journal = try Journal.inMemory()
        for source in Self.sources(3, kind: .doc, prefix: "doc") {
            try journal.upsertBoardSource(source, chunks: [source.text])
        }
        let wiki = BoardRetrievalSource(boardID: Self.board, sourceID: "wiki", kind: .doc, provenance: "w",
                                        title: "", locator: "docs/llm-wiki/topics/x.md", text: "Wiki page.")
        let understanding = BoardRetrievalSource(boardID: Self.board, sourceID: "u", kind: .record,
                                                 provenance: "u", title: "Capture", text: "A job record.")
        let module = BoardRetrievalSource(boardID: Self.board, sourceID: "module:A", kind: .subsystem,
                                          provenance: "m", title: "Module: A", locator: "A", text: "A module entry.")
        try journal.upsertBoardSource(wiki, chunks: [wiki.text])
        try journal.upsertBoardSource(understanding, chunks: [understanding.text])
        try journal.upsertBoardSource(module, chunks: [module.text])
        let first = try journal.boardChunksNeedingEmbedding(preferring: Self.board, revision: "r", limit: 2)
        #expect(first.map(\.sourceID) == ["wiki", "doc0"])
        let all = try journal.boardChunksNeedingEmbedding(preferring: Self.board, revision: "r", limit: 100)
        #expect(all.map(\.sourceID) == ["wiki", "doc0", "doc1", "doc2", "u", "module:A"])
    }

    /// Records the priority each embedding call ran at.
    final class PriorityEmbedder: BoardTextEmbedding, @unchecked Sendable {
        let base = ConceptEmbedder()
        private let lock = NSLock()
        private var calls: [([String], TaskPriority)] = []
        var revision: String { base.revision }
        var isReady: Bool { true }
        func prepare() -> Bool { true }
        func vector(for text: String) throws -> [Float]? { try base.vector(for: text) }
        func vectors(for texts: [String]) throws -> [[Float]?] {
            let priority = Task.currentPriority
            lock.withLock { calls.append((texts, priority)) }
            return try texts.map { try base.vector(for: $0) }
        }
        var batches: [([String], TaskPriority)] { lock.withLock { calls } }
    }

    @Test("with module, record and document chunks pending on the open board, documents embed first and urgently")
    func documentsEmbedFirstAtUserInitiated() async throws {
        let journal = try Journal.inMemory()
        let sources = Self.sources(2, kind: .subsystem, prefix: "module:")
            + Self.sources(2, kind: .record, prefix: "record:")
            + Self.sources(2, kind: .doc, prefix: "doc:")
        for (n, source) in sources.enumerated() {
            try journal.upsertBoardSource(source, chunks: ["Text \(n) of \(source.sourceID)."])
        }
        let embedder = PriorityEmbedder()
        let index = BoardRetrievalIndex(store: journal, embedder: embedder, embedBatchSize: 2, trace: { _ in })
        index.warm(boardID: Self.board)
        await index.drain()
        let batches = embedder.batches
        let first = try #require(batches.first)
        #expect(first.0 == ["Text 4 of doc:0.", "Text 5 of doc:1."], "\(batches.map(\.0))")
        #expect(first.1 == .userInitiated)
        #expect(batches.count == 3)
        let modules = try #require(batches.first { $0.0.contains { $0.contains("module:") } })
        #expect(modules.1 == .utility, "module entries embed in the background")
    }

    /// A store whose progress read always fails.
    final class ProgressFailingStore: BoardChunkStore, @unchecked Sendable {
        let base: Journal
        init(base: Journal) { self.base = base }
        struct Unreadable: Error {}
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
        func storeBoardChunkEmbeddings(_ rows: [BoardChunkEmbedding], revision: String) throws {
            try base.storeBoardChunkEmbeddings(rows, revision: revision)
        }
        func boardVectors(forEmbeddingKeys keys: [String], revision: String) throws -> [String: [Float]] {
            try base.boardVectors(forEmbeddingKeys: keys, revision: revision)
        }
        func lexicalBoardChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64] {
            try base.lexicalBoardChunkIDs(boardID: boardID, query: query, limit: limit)
        }
        func boardChunkVectors(boardID: UUID, revision: String) throws -> BoardVectorMatrix {
            try base.boardChunkVectors(boardID: boardID, revision: revision)
        }
        func boardChunks(ids: [Int64]) throws -> [BoardChunk] { try base.boardChunks(ids: ids) }
        func allBoardMemories(boardID: UUID) throws -> [BoardMemory] { try base.allBoardMemories(boardID: boardID) }
        func boardEmbeddingProgress(boardID: UUID, revision: String) throws -> BoardEmbeddingProgress? {
            throw Unreadable()
        }
    }

    // If the progress read fails, the batch still embeds, documents first.
    @Test("a failed progress read still embeds the batch, documents first")
    func failedProgressReadStillEmbeds() async throws {
        let journal = try Journal.inMemory()
        for (n, source) in (Self.sources(1, kind: .record, prefix: "record:")
            + Self.sources(1, kind: .doc, prefix: "doc:")).enumerated() {
            try journal.upsertBoardSource(source, chunks: ["Text \(n) of \(source.sourceID)."])
        }
        let embedder = PriorityEmbedder()
        let index = BoardRetrievalIndex(store: ProgressFailingStore(base: journal), embedder: embedder,
                                        embedBatchSize: 1, trace: { _ in })
        index.warm(boardID: Self.board)
        await index.drain()
        #expect(embedder.batches.map { $0.0.joined() } == ["Text 1 of doc:0.", "Text 0 of record:0."])
    }

    // With no open board nothing is embedded.
    @Test("old rule: with no open board, L2 is embedded ahead of documents → new rule: nothing is embedded")
    func noOpenBoardL2First() async throws {
        let journal = try Journal.inMemory()
        for (n, source) in (Self.sources(1, kind: .doc, prefix: "doc:")
            + Self.sources(1, kind: .record, prefix: "record:")).enumerated() {
            try journal.upsertBoardSource(source, chunks: ["Text \(n) of \(source.sourceID)."])
        }
        let embedder = PriorityEmbedder()
        let index = BoardRetrievalIndex(store: journal, embedder: embedder, embedBatchSize: 1, trace: { _ in })
        index.resume()
        await index.drain()
        #expect(embedder.batches.isEmpty, "\(embedder.batches.map(\.0))")
        #expect(try journal.boardChunksNeedingEmbedding(preferring: nil, revision: embedder.revision,
                                                        limit: 100).isEmpty, "the store hands out nothing")
    }

    // Documents go first only until the open board's Talk share is reached.
    @Test("once Talk can open, L2 is handed out ahead of the remaining documents")
    func l2AheadOfRemainingDocumentsOnceTalkCanOpen() throws {
        let journal = try Journal.inMemory()
        for source in Self.sources(2, kind: .doc, prefix: "doc") + Self.sources(1, kind: .record, prefix: "u")
            + Self.sources(1, kind: .subsystem, prefix: "module:") {
            try journal.upsertBoardSource(source, chunks: [source.text])
        }
        let before = try journal.boardChunksNeedingEmbedding(preferring: Self.board, revision: "r", limit: 100,
                                                             documentsFirst: true)
        #expect(before.map(\.sourceID) == ["doc0", "doc1", "u0", "module:0"])
        let after = try journal.boardChunksNeedingEmbedding(preferring: Self.board, revision: "r", limit: 100,
                                                            documentsFirst: false)
        #expect(after.map(\.sourceID) == ["u0", "module:0", "doc0", "doc1"])
    }

    @Test("documents embed first and urgently until half are in; then records and module entries go ahead")
    func orderAndPrioritySwitchAtTheTalkShare() async throws {
        let journal = try Journal.inMemory()
        let sources = Self.sources(2, kind: .doc, prefix: "doc:")
            + Self.sources(2, kind: .record, prefix: "record:")
            + Self.sources(1, kind: .subsystem, prefix: "module:")
        for (n, source) in sources.enumerated() {
            try journal.upsertBoardSource(source, chunks: ["Text \(n) of \(source.sourceID)."])
        }
        let embedder = PriorityEmbedder()
        let index = BoardRetrievalIndex(store: journal, embedder: embedder, embedBatchSize: 1, trace: { _ in })
        index.warm(boardID: Self.board)
        await index.drain()
        let order = embedder.batches.map { $0.0.joined() }
        #expect(order == ["Text 0 of doc:0.", "Text 2 of record:0.", "Text 3 of record:1.",
                          "Text 4 of module:0.", "Text 1 of doc:1."])
        let priorities = embedder.batches.map(\.1)
        #expect(priorities == [.userInitiated, .userInitiated, .userInitiated, .utility, .utility],
                "the first document is urgent; the document left after the share is met is not")
    }

    @Test("module entries in L2 leave the document share, and Talk, unchanged")
    func moduleEntriesLeaveDocumentShare() throws {
        let journal = try Journal.inMemory()
        for source in Self.sources(2, kind: .doc, prefix: "doc") + Self.sources(4, kind: .subsystem, prefix: "module:") {
            try journal.upsertBoardSource(source, chunks: [source.text])
        }
        let docs = try journal.boardChunksNeedingEmbedding(preferring: Self.board, revision: "r", limit: 100)
            .filter { $0.kind == .doc }
        try journal.storeBoardChunkEmbeddings(docs.map {
            BoardChunkEmbedding(chunkID: $0.id, embeddingKey: $0.embeddingKey, vector: [1, 0])
        }, revision: "r")
        let progress = try #require(try journal.boardEmbeddingProgress(boardID: Self.board, revision: "r"))
        #expect(progress.l2Total == 4, "the module entries are L2")
        #expect(progress.l2Pending)
        #expect(progress.documentChunks == 2 && progress.documentChunksEmbedded == 2)
        #expect(progress.documentShare == 1)
        #expect(progress.talkReady, "module entries still embedding do not hold Talk")
    }

    @Test("the store's L2 rule is the same as BoardChunk.isL2 for every kind")
    func l2RuleMatches() throws {
        let journal = try Journal.inMemory()
        var sources: [BoardRetrievalSource] = []
        for kind in BoardSourceKind.allCases {
            for locator in ["", "docs/llm-wiki/topics/a.md", "docs/other.md"] {
                sources.append(BoardRetrievalSource(boardID: Self.board, sourceID: "\(kind.rawValue)|\(locator)",
                                                    kind: kind, provenance: "p", title: "", locator: locator,
                                                    text: "Text for \(kind.rawValue) at \(locator)."))
            }
        }
        for source in sources { try journal.upsertBoardSource(source, chunks: [source.text]) }
        let progress = try #require(try journal.boardEmbeddingProgress(boardID: Self.board, revision: "r"))
        let chunks = try journal.boardChunksNeedingEmbedding(preferring: Self.board, revision: "r", limit: 100)
        #expect(progress.l2Total == chunks.filter(\.isL2).count)
        #expect(progress.total == chunks.count)
        // The document share counts document chunks only.
        #expect(progress.documentChunks == chunks.filter { $0.kind == .doc }.count)
        #expect(progress.documentFiles == sources.filter { $0.kind == .doc }.count)
        // Ordered documents first, then L2 first within each group (R13).
        let keys = chunks.map { ($0.kind == .doc ? 0 : 1) * 2 + ($0.isL2 ? 0 : 1) }
        #expect(keys == keys.sorted())
    }

    // MARK: - Progress and Talk

    @Test("progress counts L2 and all chunks, and the index reports it as it embeds")
    func progressReported() async throws {
        let journal = try Journal.inMemory()
        let embedder = BatchEmbedder()
        let index = BoardRetrievalIndex(store: journal, embedder: embedder, embedBatchSize: 2, trace: { _ in })
        let reports = ProgressLog()
        index.onProgress = { board, progress in reports.append(board, progress) }
        Self.sources(3, kind: .doc, prefix: "doc").forEach(index.upsert)
        Self.sources(2, kind: .record, prefix: "u").forEach(index.upsert)
        index.warm(boardID: Self.board)
        await index.drain()
        let all = reports.all.filter { $0.0 == Self.board }.map(\.1)
        #expect(all.contains { $0.l2Pending }, "a report was made while L2 was still being embedded")
        let last = try #require(all.last)
        let counts: [Int] = [last.l2Total, last.l2Embedded, last.total, last.embedded]
        #expect(counts == [2, 2, 5, 5])
        let documents: [Int] = [last.documentChunks, last.documentChunksEmbedded,
                                last.documentFiles, last.documentFilesDone]
        #expect(documents == [3, 3, 3, 3], "VOI-221: the three documents, counted apart from the records")
        #expect(!last.l2Pending && !last.docsPending)
        // Documents before L2; with half of them in, the records go ahead of the third.
        #expect(all.contains { $0.documentChunksEmbedded == 2 && $0.l2Embedded == 0 })
        #expect(all.contains { $0.documentChunksEmbedded == 2 && $0.l2Embedded == 2 })
    }

    final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(UUID, BoardEmbeddingProgress)] = []
        func append(_ board: UUID, _ progress: BoardEmbeddingProgress) { lock.withLock { entries.append((board, progress)) } }
        var all: [(UUID, BoardEmbeddingProgress)] { lock.withLock { entries } }
    }

    // Talk waits for half the document chunks; the rest embed while the person talks.
    @Test("old rule L2-only hold → new rule: Talk waits for half the document chunks; an unavailable embedder never holds it")
    func talkWaitsForHalfTheDocuments() {
        let pending = BoardEmbeddingProgress(l2Total: 400, l2Embedded: 400, total: 7_741, embedded: 1_000,
                                             documentChunks: 6_000, documentChunksEmbedded: 600)
        let half = BoardEmbeddingProgress(l2Total: 400, l2Embedded: 120, total: 7_741, embedded: 3_120,
                                          documentChunks: 6_000, documentChunksEmbedded: 3_000)
        var unavailable = pending
        unavailable.semanticAvailable = false
        #expect(BoardContextState.combined(memory: .ready, index: pending) == .loading)
        #expect(BoardContextState.combined(memory: .ready, index: half) == .ready, "L2 records do not hold Talk")
        #expect(BoardContextState.combined(memory: .ready, index: unavailable) == .ready)
        #expect(BoardContextState.combined(memory: .ready, index: nil) == .ready)
        // SessionManager.contextState holds the first L1; `memory` stands only until the index reports.
        #expect(BoardContextState.combined(memory: .loading, index: nil) == .loading)
    }

    @Test("old rule L2 files line → new rule: the board-open line counts documents until Talk opens")
    func progressLine() {
        #expect(BoardEmbeddingProgress(l2Total: 400, l2Embedded: 120, total: 7_741, embedded: 120,
                                       documentChunks: 6_000, documentChunksEmbedded: 0,
                                       documentFiles: 1_200, documentFilesDone: 0).line
                == "Loading knowledge base · 0 of 1,200 documents")
        #expect(BoardEmbeddingProgress(l2Total: 400, l2Embedded: 400, total: 7_741, embedded: 4_496,
                                       l2Files: 40, l2FilesDone: 40, docFiles: 1_300, docFilesDone: 700,
                                       documentChunks: 6_000, documentChunksEmbedded: 4_000).line
                == "Indexing project docs in the background · 740 of 1,340 files")
        #expect(BoardEmbeddingProgress(l2Total: 400, l2Embedded: 400, total: 7_741, embedded: 7_741).line == nil)
    }
}
