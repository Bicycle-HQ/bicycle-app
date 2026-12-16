import Foundation
import Testing
import KnowledgeBase
import GRDB
@testable import JournalKit

// L2 is the voice model's retrieval index: no working memory, tracked files plus untracked docs/ only, filled before the project-document fallback.
struct VoiceOnlyL2Tests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-0000000001B2")!
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func source(_ id: String, _ text: String, kind: BoardSourceKind, locator: String = "",
                       title: String = "Title") -> BoardRetrievalSource {
        BoardRetrievalSource(boardID: board, sourceID: id, kind: kind, provenance: "/p/\(id)", title: title,
                             locator: locator, text: text, recordedAt: at)
    }

    // MARK: - The listing

    @Test("untracked files outside docs/ are not listed; tracked files and untracked docs/ files are")
    func listingIsTrackedPlusUntrackedDocs() throws {
        let root = try ProjectDocumentIndexTests.fixture(
            ["README.md": "# Fixture", "docs/a.md": "# A", "notes/tracked.md": "# Tracked"],
            untracked: [
                "docs/b.md": "# B",
                "docs/llm-wiki/topics/new.md": "# New topic",
                "2026-09-21-082416-exported-session.txt": "An exported chat session.",
                "codex-session-01a0.md": "# Codex session",
                ".codex-scratch-wave1/README.md": "# Scratch",
                ".video-gen/notes.md": "# Video",
                ".superpowers/plan.md": "# Plan",
                "notes/untracked.md": "# Untracked outside docs",
            ])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ProjectDocuments.paths(repoPath: root.path) == [
            "README.md", "docs/a.md", "docs/b.md", "docs/llm-wiki/topics/new.md", "notes/tracked.md",
        ])
    }

    @Test("a previously indexed exported session leaves the index on the next scan")
    func exportedSessionIsRemovedOnRescan() async throws {
        let root = try ProjectDocumentIndexTests.fixture(
            ["README.md": "# Fixture"], untracked: ["codex-session-01a0.md": "# Codex session\n\nOld chat."])
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = ProjectDocumentIndexTests.index(journal)
        // What the earlier listing indexed.
        index.upsert(Self.source("doc:codex-session-01a0.md", "Old chat.", kind: .doc, locator: "codex-session-01a0.md"))
        await index.drain()
        index.scanDocuments(boardID: Self.board, repoPath: root.path)
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc) == ["doc:README.md"])
    }

    // MARK: - Working memory is not retrieved

    @Test("board open removes working-memory sources already in the index")
    func warmPurgesWorkingMemory() async throws {
        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = ProjectDocumentIndexTests.index(journal)
        index.upsert(Self.source("wm:disk", "The project is Canvas.", kind: .workingMemory))
        index.upsert(Self.source("wm:a", "The AEC was retuned.", kind: .workingMemory))
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .workingMemory).count == 2)

        index.warm(boardID: Self.board)
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .workingMemory).isEmpty)
    }

    // MARK: - L2 first

    @Test("L2 fills the slots before the fallback documents; the LLM wiki counts as L2")
    func l2BeforeFallback() async throws {
        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = ProjectDocumentIndexTests.index(journal)
        // The fallback document matches the query hardest.
        index.upsert(Self.source("doc:docs/design.md",
                                 "Echo canceller echo canceller: the echo canceller runs before recognition.",
                                 kind: .doc, locator: "docs/design.md"))
        index.upsert(Self.source("record:j1", "The job checked the echo canceller once.", kind: .record))
        index.upsert(Self.source("doc:docs/llm-wiki/topics/aec.md", "The wiki says the echo canceller is tuned.",
                                 kind: .doc, locator: "docs/llm-wiki/topics/aec.md"))
        await index.drain()

        let passages = try await BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: index.cache,
                                                trace: { _ in })
            .retrieve(boardID: Self.board, query: "echo canceller")
        let ids = passages.map(\.chunk.sourceID)
        #expect(ids.count == 3)
        #expect(ids.last == "doc:docs/design.md", "the fallback comes after every L2 passage: \(ids)")
        #expect(Set(ids.prefix(2)) == ["record:j1", "doc:docs/llm-wiki/topics/aec.md"])
    }

    @Test("the fallback answers when L2 has nothing")
    func fallbackWhenL2Empty() async throws {
        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = ProjectDocumentIndexTests.index(journal)
        index.upsert(Self.source("doc:docs/design.md", "The echo canceller runs before recognition.",
                                 kind: .doc, locator: "docs/design.md"))
        await index.drain()
        let passages = try await BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: index.cache,
                                                trace: { _ in })
            .retrieve(boardID: Self.board, query: "echo canceller")
        #expect(passages.map(\.chunk.sourceID) == ["doc:docs/design.md"])
    }

    @Test("which chunks are L2")
    func l2Membership() {
        let chunk = { (kind: BoardSourceKind, locator: String) in
            BoardChunk(id: 1, boardID: Self.board, sourceID: "s", ordinal: 0, kind: kind, provenance: "p",
                       title: "t", locator: locator, text: "x", recordedAt: Self.at)
        }
        #expect(chunk(.doc, "docs/llm-wiki/index.md").isL2)
        #expect(!chunk(.doc, "docs/design.md").isL2)
        #expect(!chunk(.doc, "README.md").isL2)
        // Module entries are in L2.
        for kind in [BoardSourceKind.overview, .record, .source, .memory, .island, .subsystem] {
            #expect(chunk(kind, "").isL2, "\(kind)")
        }
        #expect(!chunk(.workingMemory, "").isL2)
        #expect(!chunk(.code, "").isL2)
    }
}
