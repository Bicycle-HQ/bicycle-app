import Foundation
import GRDB
import Testing
@testable import KnowledgeBase
@testable import JournalKit

// A board is indexed when created or first opened with RAG on; exported chat sessions and scratch folders are never indexed.

struct IndexLifecycleTests {
    static let board = BoardRetrievalTests.board

    @Test("the reset migration empties the index and the topic and anticipated documents, and keeps job records")
    func migrationDeletesIndex() throws {
        let queue = try DatabaseQueue()
        try Journal.migrator.migrate(queue, upTo: "v9-board-chunk-embedding-key")
        try queue.write { db in
            try db.execute(sql: """
            INSERT INTO board_chunks (boardID, sourceID, ordinal, kind, provenance, title, locator, text, contentHash,
                                      recordedAt, updatedAt)
            VALUES ('b', 's', 0, 'doc', 'p', 't', 'l', 'text', 'h', 0, 0)
            """)
            try db.execute(sql: "INSERT INTO board_chunks_fts (rowid, title, text) VALUES (1, 't', 'text')")
            for kind in ["record", "anticipated", "understanding"] {
                try db.execute(sql: """
                INSERT INTO board_documents (boardID, kind, docID, title, markdown, createdAt, updatedAt)
                VALUES ('b', ?, 'd', 't', 'm', 0, 0)
                """, arguments: [kind])
            }
        }
        let journal = try Journal(queue: queue)
        let (chunks, fts, kinds) = try journal.queue.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM board_chunks"),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM board_chunks_fts"),
             try String.fetchAll(db, sql: "SELECT kind FROM board_documents"))
        }
        #expect(chunks == 0)
        #expect(fts == 0)
        #expect(kinds == ["record"])
    }

    static func project() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try "# Readme\n\nThe capture path.".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "# Notes\n\nEcho cancellation.".write(to: root.appendingPathComponent("docs/notes.md"), atomically: true,
                                                  encoding: .utf8)
        return root
    }

    // A board with no index is indexed when it opens with RAG on; a rescan alone indexes nothing.
    @Test("a board with no index is not indexed by a rescan alone")
    func existingBoardGetsNoBackfillFromRescan() async throws {
        let journal = try Journal.inMemory()
        let root = try Self.project()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        index.scanDocuments(boardID: Self.board, repoPath: root.path)
        await index.drain()
        #expect(try BoardRetrievalTests.chunkCount(journal) == 0)
        #expect(try !journal.isBoardIndexed(boardID: Self.board))
    }

    @Test("a board is indexed when it is created, and rescanned after")
    func createdBoardIsIndexed() async throws {
        let journal = try Journal.inMemory()
        let root = try Self.project()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        index.create(boardID: Self.board, repoPath: root.path)
        await index.drain()
        #expect(try journal.isBoardIndexed(boardID: Self.board))
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc) == ["doc:README.md", "doc:docs/notes.md"])

        try "# More\n\nLatency.".write(to: root.appendingPathComponent("docs/more.md"), atomically: true, encoding: .utf8)
        index.scanDocuments(boardID: Self.board, repoPath: root.path)
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc).count == 3)
    }

    @Test("exported chat sessions and scratch folders are never documents, even when tracked")
    func noiseIsNeverIndexed() {
        for noise in [
            "2026-09-21-082416-usersmarmikpandyacanvas-mac2026-09-20-190659.txt",
            "notes/2026-09-04-201922-local-command-caveatcaveat-the-messages-below.txt",
            "codex-session-01a0b562-40a6-76f1-85cf-e0063566ad2c.md",
            ".codex-scratch-wave1/README.md",
            ".codex-scratch-wave1/docs/superpowers/plans/plan.md",
            ".superpowers/sdd/2026-08-22-voi-queue-pipeline/task-Q8-report.md",
            ".video-gen/storyboard.md",
            "scratch/ideas.md",
            "tmp/notes.md",
        ] {
            #expect(!ProjectDocuments.isDocument(noise), "\(noise) is noise")
        }
        for document in ["README.md", "docs/llm-wiki/index.md", "docs/design-deep-project-memory-2026-09-24.md",
                         "CLAUDE.md", "web/openui-island/CONTRACT.md"] {
            #expect(ProjectDocuments.isDocument(document), "\(document) is a document")
        }
    }
}
