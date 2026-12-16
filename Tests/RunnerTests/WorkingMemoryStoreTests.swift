import Foundation
import Testing
@testable import KnowledgeBase

/// The per-board half of `FactStore`: one `WorkingMemory` file per board, written under the same lock-file
/// and durable, atomic publish the session documents use.
struct WorkingMemoryStoreTests {

    private static func tempStore(_ label: String) -> FactStore {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wmstore-\(label)-\(UUID().uuidString)", isDirectory: true)
        return FactStore(directory: root.appendingPathComponent("sessions", isDirectory: true))
    }

    private static func memory(boardID: UUID, version: Int = 0, disk: String = "disk") -> WorkingMemory {
        WorkingMemory(
            boardID: boardID,
            repoPath: "/repo",
            version: version,
            disk: disk,
            cache: [WorkingMemory.CacheEntry(
                id: "c1", text: "found it", source: "lookup",
                writtenAt: Date(timeIntervalSince1970: 1_700_000_000)
            )],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100),
            producedByJob: "job-1",
            transcriptOffsets: [:]
        )
    }

    @Test("a board's memory lives at <directory>/boards/<board uuid>.json")
    func perBoardPath() throws {
        let store = Self.tempStore("path")
        let boardID = UUID()
        #expect(store.boardsDirectory == store.directory.appendingPathComponent("boards", isDirectory: true))
        #expect(store.memoryURL(for: boardID)
            == store.directory.appendingPathComponent("boards", isDirectory: true)
                .appendingPathComponent("\(boardID.uuidString).json"))

        _ = try store.save(Self.memory(boardID: boardID), expectedVersion: 0)
        #expect(FileManager.default.fileExists(atPath: store.memoryURL(for: boardID).path))
        // A second board never shares the file.
        #expect(try store.load(boardID: UUID()) == nil)
    }

    @Test("the default store keeps boards beside sessions, at facts/boards")
    func defaultBoardsDirectory() {
        let store = FactStore()
        #expect(store.directory == FactStore.defaultDirectory)
        #expect(store.directory.lastPathComponent == "sessions")
        #expect(store.boardsDirectory == FactStore.defaultBoardsDirectory)
        #expect(store.boardsDirectory.standardizedFileURL
            == store.directory.deletingLastPathComponent()
                .appendingPathComponent("boards", isDirectory: true).standardizedFileURL)
    }

    @Test("load returns nil when the board has no memory file")
    func loadAbsent() throws {
        let store = Self.tempStore("absent")
        #expect(try store.load(boardID: UUID()) == nil)
    }

    @Test("save then load round-trips, and save stamps the next version")
    func saveLoadRoundTrip() throws {
        let store = Self.tempStore("roundtrip")
        let boardID = UUID()
        let saved = try store.save(Self.memory(boardID: boardID, version: 0), expectedVersion: 0)
        #expect(saved.version == 1)
        let loaded = try #require(try store.load(boardID: boardID))
        #expect(loaded == saved)

        let second = try store.save(Self.memory(boardID: boardID, disk: "new disk"), expectedVersion: 1)
        #expect(second.version == 2)
        #expect(try store.load(boardID: boardID)?.disk == "new disk")
    }

    @Test("a write made against a stale version is rejected and changes nothing")
    func staleVersionRejected() throws {
        let store = Self.tempStore("stale")
        let boardID = UUID()
        _ = try store.save(Self.memory(boardID: boardID, disk: "v1"), expectedVersion: 0)
        _ = try store.save(Self.memory(boardID: boardID, disk: "v2"), expectedVersion: 1)

        #expect(throws: WorkingMemoryStoreError.staleVersion(boardID: boardID, expected: 1, found: 2)) {
            _ = try store.save(Self.memory(boardID: boardID, disk: "late"), expectedVersion: 1)
        }
        let onDisk = try #require(try store.load(boardID: boardID))
        #expect(onDisk.version == 2)
        #expect(onDisk.disk == "v2")
    }

    @Test("withLockedMemory hands nil for a new board and writes what the closure leaves")
    func withLockedMemoryWrites() throws {
        let store = Self.tempStore("locked")
        let boardID = UUID()
        let sawNil = try store.withLockedMemory(boardID: boardID) { current -> Bool in
            let wasNil = current == nil
            current = Self.memory(boardID: boardID, version: 5)
            return wasNil
        }
        #expect(sawNil)
        #expect(try store.load(boardID: boardID)?.version == 5)

        // Leaving it nil writes nothing.
        let other = UUID()
        try store.withLockedMemory(boardID: other) { _ in }
        #expect(!FileManager.default.fileExists(atPath: store.memoryURL(for: other).path))
    }

    @Test("a board with no memory carries over its session's old fact store once, leaving the old file untouched")
    func carryOverFromSessionDocument() throws {
        let store = Self.tempStore("carry")
        let boardID = UUID()
        let sessionID = "session-carry"
        let metadata = MetadataBlock(
            productIntent: "A voice canvas.",
            architecture: [Entry(id: "a1", text: "SwiftPM targets", source: "README", addedAt: "2026-09-01T00:00:00Z")]
        )
        // Stored newest first, 25 of them: the carry-over keeps the newest 20, newest last.
        let summaries = (0..<25).reversed().map { index in
            Summary(turnID: "turn-\(index)", at: "2026-09-01T00:00:\(String(format: "%02d", index))Z",
                    kind: .dispatched, text: "summary \(index)")
        }
        let old = FactStoreDocument(
            sessionID: sessionID, repoPath: "/repo/canvas",
            metadata: metadata, summaries: summaries, metadataOrigin: .cache
        )
        try store.save(old)
        let oldBytes = try Data(contentsOf: store.url(for: sessionID))

        let carried = try #require(try store.load(boardID: boardID, carryOverFromSessionID: sessionID))
        #expect(carried.version == 1)
        #expect(carried.boardID == boardID)
        #expect(carried.repoPath == "/repo/canvas")
        #expect(carried.disk.contains("Intent: A voice canvas."))
        #expect(carried.disk.contains("- [a1] SwiftPM targets  (source: README)"))
        #expect(!carried.disk.hasPrefix("# PROJECT"))
        #expect(carried.cache.count == 20)
        #expect(carried.cache.first?.id == "turn-5")
        #expect(carried.cache.last?.id == "turn-24")
        #expect(carried.cache.last?.text == "summary 24")
        #expect(carried.cache.allSatisfy { $0.source == "fact store carry-over" })

        #expect(try store.load(boardID: boardID) == carried)
        #expect(try Data(contentsOf: store.url(for: sessionID)) == oldBytes)
    }

    @Test("carry-over does nothing when the session has no old file, or the board already has memory")
    func carryOverOnlyWhenApplicable() throws {
        let store = Self.tempStore("nocarry")
        #expect(try store.load(boardID: UUID(), carryOverFromSessionID: "never-written") == nil)

        let boardID = UUID()
        let saved = try store.save(Self.memory(boardID: boardID, disk: "existing"), expectedVersion: 0)
        try store.save(FactStoreDocument(sessionID: "s", repoPath: "/r", summaries: [
            Summary(turnID: "t", at: "2026-09-01T00:00:00Z", kind: .typed, text: "old")
        ]))
        #expect(try store.load(boardID: boardID, carryOverFromSessionID: "s") == saved)
    }

    // MARK: -: no seed as version 0

    /// The Haiku fact seed is gone.
    @Test("a board with no L1 row renders no L1, not a seed")
    func noSeedAsVersionZero() throws {
        let repoPath = "/nonexistent/voi-221/no-seed"
        let seedText = "Seed text the Haiku run wrote before VOI-221."
        let store = Self.tempStore("noseed")
        let repos = store.directory.deletingLastPathComponent().appendingPathComponent("repos", isDirectory: true)
        try FileManager.default.createDirectory(at: repos, withIntermediateDirectories: true)
        try seedText.write(to: repos.appendingPathComponent("\(MetadataCache.key(forRepoPath: repoPath)).disk.txt"),
                           atomically: true, encoding: .utf8)
        let boardID = UUID()

        #expect(try store.load(boardID: boardID) == nil)
        #expect(try store.load(boardID: boardID, carryOverFromSessionID: "no-such-session") == nil)

        let assembled = try VoiceContext(store: store, repoCache: MetadataCache(directory: repos))
            .assemble(sessionID: "s1", boardID: boardID)
        #expect(assembled.memoryVersion == nil)
        #expect(!assembled.prompt.contains(seedText))
        #expect(!FileManager.default.fileExists(atPath: store.memoryURL(for: boardID).path))
    }

    @Test("deleteMemory removes the board's file, and is quiet when there is none")
    func deleteMemoryRemovesFile() throws {
        let store = Self.tempStore("delete")
        let boardID = UUID()
        _ = try store.save(Self.memory(boardID: boardID), expectedVersion: 0)
        #expect(FileManager.default.fileExists(atPath: store.memoryURL(for: boardID).path))

        try store.deleteMemory(boardID: boardID)
        #expect(!FileManager.default.fileExists(atPath: store.memoryURL(for: boardID).path))
        #expect(try store.load(boardID: boardID) == nil)
        try store.deleteMemory(boardID: UUID())
    }

    // MARK: -: the two addressed store operations

    private static func cacheEntry(_ id: String, _ text: String, source: String = "manager",
                                   at seconds: TimeInterval = 1_700_000_000) -> WorkingMemory.CacheEntry {
        WorkingMemory.CacheEntry(id: id, text: text, source: source,
                                 writtenAt: Date(timeIntervalSince1970: seconds))
    }

    @Test("updateCache upserts by id, replacing text, source and write time on an existing id")
    func updateCacheUpsertsByID() throws {
        let store = Self.tempStore("upsert")
        let boardID = UUID()
        _ = try store.save(Self.memory(boardID: boardID), expectedVersion: 0)

        let updated = try store.updateCache(
            boardID: boardID,
            upserts: [Self.cacheEntry("c1", "found it again", source: "dispatch", at: 1_700_000_900),
                      Self.cacheEntry("c2", "a second finding", source: "painter")],
            removals: [],
            expectedVersion: 1)

        #expect(updated.version == 2)
        let byID = Dictionary(uniqueKeysWithValues: updated.cache.map { ($0.id, $0) })
        #expect(byID["c1"]?.text == "found it again")
        #expect(byID["c1"]?.source == "dispatch")
        #expect(byID["c1"]?.writtenAt == Date(timeIntervalSince1970: 1_700_000_900))
        #expect(byID["c2"]?.text == "a second finding")
        #expect(updated.cache.count == 2)
        #expect(try store.load(boardID: boardID)?.cache.count == 2)
    }

    @Test("updateCache removes entries by id and leaves the disk untouched")
    func updateCacheRemovesAndLeavesDisk() throws {
        let store = Self.tempStore("remove")
        let boardID = UUID()
        _ = try store.save(Self.memory(boardID: boardID, disk: "the big picture"), expectedVersion: 0)

        let updated = try store.updateCache(
            boardID: boardID,
            upserts: [Self.cacheEntry("c2", "second")],
            removals: ["c1"],
            expectedVersion: 1)

        #expect(updated.cache.map(\.id) == ["c2"])
        #expect(updated.disk == "the big picture")
        #expect(try store.load(boardID: boardID)?.disk == "the big picture")
    }

    @Test("updateDisk replaces the disk and leaves the cache untouched")
    func updateDiskLeavesCache() throws {
        let store = Self.tempStore("disk")
        let boardID = UUID()
        _ = try store.save(Self.memory(boardID: boardID, disk: "old picture"), expectedVersion: 0)

        let updated = try store.updateDisk(boardID: boardID, text: "new picture", expectedVersion: 1)

        #expect(updated.disk == "new picture")
        #expect(updated.version == 2)
        #expect(updated.cache.map(\.id) == ["c1"])
        #expect(updated.cache.first?.text == "found it")
        #expect(try store.load(boardID: boardID)?.cache.first?.text == "found it")
    }

    @Test("both operations reject a stale expected version and store nothing")
    func updatesRejectStaleVersion() throws {
        let store = Self.tempStore("stale")
        let boardID = UUID()
        _ = try store.save(Self.memory(boardID: boardID, disk: "v1 disk"), expectedVersion: 0)

        #expect(throws: WorkingMemoryStoreError.self) {
            _ = try store.updateCache(boardID: boardID, upserts: [Self.cacheEntry("c9", "nope")],
                                      removals: [], expectedVersion: 0)
        }
        #expect(throws: WorkingMemoryStoreError.self) {
            _ = try store.updateDisk(boardID: boardID, text: "nope", expectedVersion: 7)
        }
        let stored = try #require(try store.load(boardID: boardID))
        #expect(stored.version == 1)
        #expect(stored.disk == "v1 disk")
        #expect(stored.cache.map(\.id) == ["c1"])
    }

    @Test("either operation starts a board that has no memory yet at version 0")
    func updatesStartAnEmptyBoard() throws {
        let store = Self.tempStore("fresh")
        let boardID = UUID()
        let updated = try store.updateCache(boardID: boardID, upserts: [Self.cacheEntry("c1", "first")],
                                            removals: [], expectedVersion: 0)
        #expect(updated.version == 1)
        #expect(updated.disk == "")
        #expect(updated.cache.map(\.id) == ["c1"])
    }
}
