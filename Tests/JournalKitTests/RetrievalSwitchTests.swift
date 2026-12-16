import Foundation
import Testing
import GRDB
@testable import KnowledgeBase
@testable import EmbeddingKit
@testable import JournalKit

// RAG (L2) is one global switch, off by default. On, indexing waits for Granite, and a migration deletes all earlier chunks, FTS rows and vectors.
struct RetrievalSwitchTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-0000000052A1")!

    static func doc(_ id: String) -> BoardRetrievalSource {
        BoardRetrievalSource(boardID: board, sourceID: "doc:\(id).md", kind: .doc, provenance: "/r/\(id).md",
                             title: id, locator: "\(id).md", text: "The echo canceller runs before recognition.")
    }

    // MARK: - The setting

    @Test("the switch is off by default and is stored as one app row")
    func settingDefaultsOff() {
        #expect(!BoardRetrievalSettings().enabled)
        #expect(!BoardRetrievalSettings(rows: [:]).enabled)
        #expect(BoardRetrievalSettings.fieldNames.contains(BoardRetrievalSettings.enabledKey))
        let on = BoardRetrievalSettings(enabled: true)
        #expect(on.rows[BoardRetrievalSettings.enabledKey] == "true")
        #expect(BoardRetrievalSettings(rows: on.rows).enabled)
        #expect(BoardRetrievalSettings(rows: on.rows).jevRerankEnabled == on.jevRerankEnabled)
        #expect(BoardRetrievalSettings().keywordSearchEnabled)
        #expect(BoardRetrievalSettings(rows: [:]).keywordSearchEnabled,
                "existing installations retain keyword search")
        let vectorOnly = BoardRetrievalSettings(enabled: true, keywordSearchEnabled: false)
        #expect(!BoardRetrievalSettings(rows: vectorOnly.rows).keywordSearchEnabled)
    }

    // MARK: - Off: nothing is indexed

    @Test("with the switch off, creating, warming and writing index nothing")
    func offIndexesNothing() async throws {
        let journal = try Journal.inMemory()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), isEnabled: { false },
                                        documents: { _, _ in [Self.doc("a")] }, trace: { _ in })
        index.create(boardID: Self.board, repoPath: "/r")
        index.upsert(Self.doc("b"))
        index.warm(boardID: Self.board, repoPath: "/r")
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc).isEmpty)
        #expect(try !journal.isBoardIndexed(boardID: Self.board))
    }

    // MARK: - On: indexing waits for Granite

    @Test("with the switch on and the model not downloaded, indexing waits, then runs when resumed")
    func waitsForTheModel() async throws {
        let journal = try Journal.inMemory()
        let embedder = LocalEmbedderTests.Switchable(revision: "granite-test", value: 1, available: false)
        let index = BoardRetrievalIndex(store: journal, embedder: embedder, waitsForEmbedder: true,
                                        documents: { _, _ in [Self.doc("a")] }, trace: { _ in })
        index.create(boardID: Self.board, repoPath: "/r")
        // Creating a board opens it; only the open board is embedded.
        index.warm(boardID: Self.board, repoPath: "/r")
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc).isEmpty, "nothing before the model")

        embedder.makeAvailable()
        index.resume()
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc) == ["doc:a.md"])
        let progress = try #require(try journal.boardEmbeddingProgress(boardID: Self.board, revision: "granite-test"))
        #expect(progress.embedded == progress.total)
    }

    // MARK: - Boards made while RAG was off

    final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [BoardEmbeddingProgress] = []
        func append(_ progress: BoardEmbeddingProgress) { lock.lock(); stored.append(progress); lock.unlock() }
        var all: [BoardEmbeddingProgress] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    @Test("with RAG on, a board with no index is indexed when it opens, with progress that does not hold Talk")
    func openIndexesInBackground() async throws {
        let journal = try Journal.inMemory()
        let reports = Reports()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(),
                                        documents: { _, _ in [Self.doc("a"), Self.doc("b")] }, trace: { _ in })
        index.onProgress = { board, progress in if board == Self.board { reports.append(progress) } }
        #expect(try !journal.isBoardIndexed(boardID: Self.board))
        index.warm(boardID: Self.board, repoPath: "/r")
        await index.drain()
        #expect(try journal.isBoardIndexed(boardID: Self.board))
        #expect(Set(try journal.boardSourceIDs(boardID: Self.board, kind: .doc)) == ["doc:a.md", "doc:b.md"])
        #expect(!reports.all.isEmpty, "progress is reported")
        #expect(reports.all.allSatisfy { !$0.holdsTalk })
        // A created board is held until half its document chunks are embedded.
        let pending = BoardEmbeddingProgress(l2Total: 0, l2Embedded: 0, total: 4, embedded: 1,
                                             documentChunks: 4, documentChunksEmbedded: 1)
        var background = pending
        background.holdsTalk = false
        #expect(BoardContextState.combined(memory: .ready, index: background) == .ready)
        #expect(BoardContextState.combined(memory: .ready, index: pending) == .loading, "a created board still waits")
    }

    @Test("a board created with an index keeps holding Talk while its L2 embeds")
    func createdHoldsTalk() async throws {
        let journal = try Journal.inMemory()
        let reports = Reports()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(),
                                        documents: { _, _ in [Self.doc("a")] }, trace: { _ in })
        index.onProgress = { board, progress in if board == Self.board { reports.append(progress) } }
        index.create(boardID: Self.board, repoPath: "/r")
        // Creating a board opens it; only the open board is embedded.
        index.warm(boardID: Self.board, repoPath: "/r")
        await index.drain()
        #expect(!reports.all.isEmpty)
        #expect(reports.all.allSatisfy { $0.holdsTalk })
    }

    // MARK: - Turning the switch on with a board open

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        var isOn: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ on: Bool) { lock.lock(); value = on; lock.unlock() }
    }

    @Test("turning RAG on while a board is open indexes that board now, in the background")
    func switchedOnIndexesOpenBoard() async throws {
        let journal = try Journal.inMemory()
        let rag = Flag(false)
        let reports = Reports()
        let service = BoardRetrievalService(store: journal, indexEmbedder: ConceptEmbedder(),
                                            queryEmbedder: ConceptEmbedder(), isEnabled: { rag.isOn },
                                            documents: { _, _ in [Self.doc("a"), Self.doc("b")] },
                                            trace: { _ in })
        service.index.onProgress = { board, progress in if board == Self.board { reports.append(progress) } }
        // The board opened while RAG was off: nothing was indexed.
        service.warm(boardID: Self.board, repoPath: "/r")
        await service.index.drain()
        #expect(try !journal.isBoardIndexed(boardID: Self.board))

        rag.set(true)
        service.switchedOn(openBoard: Self.board, repoPath: "/r")
        await service.index.drain()
        #expect(try journal.isBoardIndexed(boardID: Self.board), "indexed without waiting for the next open")
        #expect(Set(try journal.boardSourceIDs(boardID: Self.board, kind: .doc)) == ["doc:a.md", "doc:b.md"])
        #expect(!reports.all.isEmpty, "progress is reported")
        #expect(reports.all.allSatisfy { !$0.holdsTalk }, "Talk is not held")
    }

    @Test("turning RAG on before Granite is downloaded queues the open board until the model lands")
    func switchedOnWaitsForTheModel() async throws {
        let journal = try Journal.inMemory()
        let embedder = LocalEmbedderTests.Switchable(revision: "granite-test", value: 1, available: false)
        let service = BoardRetrievalService(store: journal, indexEmbedder: embedder, queryEmbedder: ConceptEmbedder(),
                                            waitsForEmbedder: true,
                                            documents: { _, _ in [Self.doc("a")] }, trace: { _ in })
        service.switchedOn(openBoard: Self.board, repoPath: "/r")
        await service.index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc).isEmpty, "nothing before the model")

        embedder.makeAvailable()
        service.index.resume()
        await service.index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc) == ["doc:a.md"])
    }

    @Test("turning RAG on with no board open indexes nothing")
    func switchedOnWithoutBoard() async throws {
        let journal = try Journal.inMemory()
        let service = BoardRetrievalService(store: journal, indexEmbedder: ConceptEmbedder(),
                                            queryEmbedder: ConceptEmbedder(),
                                            documents: { _, _ in [Self.doc("a")] }, trace: { _ in })
        service.switchedOn(openBoard: nil)
        await service.index.drain()
        #expect(try !journal.isBoardIndexed(boardID: Self.board))
    }

    // MARK: - Granite only

    @Test("the app's embedders are Granite's, with no fallback")
    func graniteOnly() throws {
        let journal = try Journal.inMemory()
        let service = BoardRetrievalService.local(store: journal,
                                                  modelDirectory: LocalEmbedderTests.temporaryDirectory())
        #expect(service.index.embedder is GraniteEmbedder)
        #expect(service.queryEmbedder is GraniteEmbedder)
        #expect(!service.index.embedder.prepare(), "not downloaded: no model, and nothing answers instead")
    }

    // MARK: - The migration

    @Test("a migration after the existing ones deletes every chunk, FTS row and vector")
    func migrationDeletesIndex() throws {
        let queue = try DatabaseQueue()
        try Journal.migrator.migrate(queue, upTo: "v10-index-reset")
        try queue.write { db in
            try db.execute(sql: """
            INSERT INTO board_chunks (boardID, sourceID, ordinal, kind, provenance, title, locator, text,
                                      contentHash, recordedAt, updatedAt, embeddingRevision, embeddingDimension,
                                      vector, embeddingKey)
            VALUES ('b', 'doc:a', 0, 'doc', 'p', 't', '', 'text', 'h', 0, 0, 'apple-nl-sentence-en-r1', 2,
                    x'0000803F0000803F', 'k')
            """)
            try db.execute(sql: "INSERT INTO board_chunks_fts (rowid, title, text) VALUES (1, 't', 'text')")
        }
        try Journal.migrator.migrate(queue)
        let counts = try queue.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM board_chunks") ?? -1,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM board_chunks_fts") ?? -1)
        }
        #expect(counts.0 == 0)
        #expect(counts.1 == 0)
        let applied = try queue.read { db in try Journal.migrator.appliedIdentifiers(db) }
        #expect(applied.contains("v11-granite-index-reset"))
    }
}
