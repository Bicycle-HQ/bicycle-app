import Foundation
import Testing
import Base
import KnowledgeBase
import GRDB
@testable import JournalKit

// The board working memory in the journal. Tests use in-memory databases or temp directories.
struct JournalWorkingMemoryTests {

    private static func memory(boardID: UUID, version: Int = 0, disk: String = "disk") -> WorkingMemory {
        var memory = WorkingMemory(
            boardID: boardID,
            repoPath: "/repo",
            version: version,
            disk: disk,
            cache: [WorkingMemory.CacheEntry(id: "c1", text: "found it", source: "lookup",
                                             writtenAt: Date(timeIntervalSince1970: 1_700_000_000))],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100),
            producedByJob: "job-1",
            transcriptOffsets: ["s1": 42]
        )
        memory.recordedJobIDs = ["j1", "j2"]
        return memory
    }

    private static func tempDirectory(_ label: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wmjournal-\(label)-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("the migration creates the working_memory table")
    func migrationCreatesTable() throws {
        let journal = try Journal.inMemory()
        let columns = try journal.queue.read { db in try db.columns(in: "working_memory").map(\.name) }
        #expect(Set(columns) == ["boardID", "version", "memory", "updatedAt"])
    }

    @Test("a board with no row loads nil")
    func missingRowLoadsNil() throws {
        let store = JournalWorkingMemoryStore(journal: try Journal.inMemory())
        #expect(try store.load(boardID: UUID()) == nil)
    }

    @Test("save against version 0 writes version 1, and it reads back whole")
    func saveRoundTrip() throws {
        let store = JournalWorkingMemoryStore(journal: try Journal.inMemory())
        let boardID = UUID()
        let saved = try store.save(Self.memory(boardID: boardID), expectedVersion: 0)
        #expect(saved.version == 1)
        let loaded = try #require(try store.load(boardID: boardID))
        #expect(loaded == saved)
        #expect(loaded.recordedJobIDs == ["j1", "j2"])
        #expect(loaded.transcriptOffsets == ["s1": 42])

        let again = try store.save(Self.memory(boardID: boardID, disk: "second"), expectedVersion: 1)
        #expect(again.version == 2)
        #expect(try store.load(boardID: boardID)?.disk == "second")
    }

    @Test("a stale expected version is rejected and the row is left as it was")
    func staleVersionRejected() throws {
        let journal = try Journal.inMemory()
        let store = JournalWorkingMemoryStore(journal: journal)
        let boardID = UUID()
        _ = try store.save(Self.memory(boardID: boardID, disk: "first"), expectedVersion: 0)

        #expect(throws: WorkingMemoryStoreError.staleVersion(boardID: boardID, expected: 0, found: 1)) {
            try store.save(Self.memory(boardID: boardID, disk: "late"), expectedVersion: 0)
        }
        #expect(throws: WorkingMemoryStoreError.staleVersion(boardID: boardID, expected: 0, found: 1)) {
            try journal.writeWorkingMemory(Self.memory(boardID: boardID, version: 1, disk: "late"), expectedVersion: 0)
        }
        #expect(try store.load(boardID: boardID)?.disk == "first")
        #expect(try store.load(boardID: boardID)?.version == 1)
    }

    @Test("concurrent saves against the same version: exactly one succeeds")
    func concurrentSaves() async throws {
        let path = Self.tempDirectory("concurrent").appendingPathComponent("journal.sqlite").path
        let journal = try Journal(path: path)
        let store = JournalWorkingMemoryStore(journal: journal)
        let boardID = UUID()

        let results = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<8 {
                group.addTask {
                    (try? store.save(Self.memory(boardID: boardID, disk: "writer \(index)"), expectedVersion: 0)) != nil
                }
            }
            var out: [Bool] = []
            for await result in group { out.append(result) }
            return out
        }
        #expect(results.filter { $0 }.count == 1)
        #expect(try store.load(boardID: boardID)?.version == 1)
    }

    @Test("Clear Board's stores keep working memory with memory unticked; deleteMemory removes only that board's")
    func clearKeepsWorkingMemoryUnlessMemoryTicked() throws {
        let journal = try Journal.inMemory()
        let store = JournalWorkingMemoryStore(journal: journal)
        let board = UUID(), other = UUID()
        _ = try store.save(Self.memory(boardID: board), expectedVersion: 0)
        _ = try store.save(Self.memory(boardID: other), expectedVersion: 0)

        // `SessionManager.clearBoard(_:memory: false)`: the ledger clear, then the activity purge.
        try journal.clear(boardID: board, memory: false)
        try journal.purge(boardID: board)
        #expect(try store.load(boardID: board) != nil, "Clear without memory keeps working memory")

        // With memory ticked, `clearBoard` also calls `deleteMemory`.
        try journal.clear(boardID: board, memory: true)
        try store.deleteMemory(boardID: board)
        #expect(try store.load(boardID: board) == nil)
        #expect(try store.load(boardID: other) != nil)
    }

    @Test("a board with a standing tombstone reads as having no memory")
    func tombstonedBoardHidden() throws {
        let journal = try Journal.inMemory()
        let store = JournalWorkingMemoryStore(journal: journal)
        let board = UUID()
        _ = try store.save(Self.memory(boardID: board), expectedVersion: 0)
        try journal.append(JournalEvent(sessionID: "s", boardID: board, kind: .boardDeleted))
        #expect(try store.load(boardID: board) == nil)
    }

    @Test("deleteMemory removes the row, and is quiet when there is none")
    func deleteMemory() throws {
        let store = JournalWorkingMemoryStore(journal: try Journal.inMemory())
        let board = UUID()
        _ = try store.save(Self.memory(boardID: board), expectedVersion: 0)
        try store.deleteMemory(boardID: board)
        #expect(try store.load(boardID: board) == nil)
        try store.deleteMemory(boardID: UUID())
    }

    // MARK: - Shared load semantics, on both backends

    enum Backend: String, CaseIterable, Sendable { case file, journal }

    /// A store of the given backend with session facts in a temp directory.
    private static func store(_ backend: Backend) throws -> any WorkingMemoryStore {
        let root = tempDirectory("shared-\(backend.rawValue)")
        let sessions = FactStore(directory: root.appendingPathComponent("sessions", isDirectory: true))
        switch backend {
        case .file:
            return sessions
        case .journal:
            return JournalWorkingMemoryStore(journal: try Journal.inMemory(), sessionFacts: sessions)
        }
    }

    private static func writeSession(_ store: any WorkingMemoryStore, sessionID: String, repoPath: String) throws {
        try store.sessionFacts.save(FactStoreDocument(
            sessionID: sessionID, repoPath: repoPath,
            metadata: MetadataBlock(productIntent: "carried intent"),
            summaries: [Summary(turnID: "t1", at: "2026-09-01T00:00:00Z", kind: .typed, text: "old summary")],
            metadataOrigin: .cache
        ))
    }

    @Test("carry-over from a session file writes version 1", arguments: Backend.allCases)
    func carryOverWritesV1(backend: Backend) throws {
        let store = try Self.store(backend)
        try Self.writeSession(store, sessionID: "s", repoPath: "/r")
        let board = UUID()

        let carried = try #require(try store.load(boardID: board, carryOverFromSessionID: "s"))
        #expect(carried.version == 1)
        #expect(carried.disk.contains("carried intent"))
        #expect(carried.cache.map(\.text) == ["old summary"])
        #expect(try store.load(boardID: board) == carried)
        #expect(throws: WorkingMemoryStoreError.self) { try store.save(carried, expectedVersion: 0) }
    }

    @Test("no memory and nothing to carry over loads nil, and nothing is written (VOI-221)",
          arguments: Backend.allCases)
    func noMemoryLoadsNil(backend: Backend) throws {
        let store = try Self.store(backend)
        let board = UUID()
        #expect(try store.load(boardID: board) == nil)
        #expect(try store.load(boardID: board, carryOverFromSessionID: "none") == nil)
        #expect(try store.readMemoryRecord(boardID: board) == nil)
    }

    @Test("an existing memory wins over carry-over", arguments: Backend.allCases)
    func existingWins(backend: Backend) throws {
        let store = try Self.store(backend)
        try Self.writeSession(store, sessionID: "s", repoPath: "/r")
        let board = UUID()
        let saved = try store.save(Self.memory(boardID: board, disk: "saved"), expectedVersion: 0)
        #expect(try store.load(boardID: board) == saved)
        #expect(try store.load(boardID: board, carryOverFromSessionID: "s") == saved)
    }
}
