import Foundation

/// Backends supply the storage primitives; `load`, `save` and `deleteMemory` are written once so
/// carry-over and the version check cannot differ.
public protocol WorkingMemoryStore: Sendable {
    /// Throws `WorkingMemoryStoreError.unreadable` for a stored value that does not decode.
    func readMemoryRecord(boardID: UUID) throws -> WorkingMemory?

    /// Writes only when the stored version (0 if none) equals `expectedVersion`, else throws `.staleVersion`. Atomic.
    func writeMemoryRecord(_ memory: WorkingMemory, expectedVersion: Int) throws

    /// A board with none is not an error.
    func deleteMemoryRecord(boardID: UUID) throws

    var sessionFacts: FactStore { get }
}

extension WorkingMemoryStore {
    /// Writes nothing, so the per-turn voice path stays a read.
    public func load(boardID: UUID) throws -> WorkingMemory? {
        try readMemoryRecord(boardID: boardID)
    }

    /// Plus a one-time carry-over from the old session file, saved against version 0. If another
    /// writer saved first, its value is returned.
    public func load(
        boardID: UUID, carryOverFromSessionID sessionID: String?
    ) throws -> WorkingMemory? {
        if let existing = try readMemoryRecord(boardID: boardID) { return existing }
        guard let sessionID,
              FileManager.default.fileExists(atPath: sessionFacts.url(for: sessionID).path),
              let old = try? sessionFacts.load(sessionID: sessionID) else {
            return nil
        }
        let carried = FactStore.carryOver(from: old, boardID: boardID)
        do {
            try writeMemoryRecord(carried, expectedVersion: 0)
            return carried
        } catch WorkingMemoryStoreError.staleVersion {
            return try readMemoryRecord(boardID: boardID)
        }
    }

    /// Rejects with `.staleVersion` when another writer saved in between; otherwise stores at `expectedVersion + 1`.
    @discardableResult
    public func save(_ memory: WorkingMemory, expectedVersion: Int) throws -> WorkingMemory {
        var saved = memory
        saved.version = expectedVersion + 1
        try writeMemoryRecord(saved, expectedVersion: expectedVersion)
        return saved
    }

    /// One checked write, so a two-part change cannot land half. A board with no memory is edited
    /// from version 0. `edit` may override `updatedAt`.
    @discardableResult
    public func update(
        boardID: UUID,
        expectedVersion: Int,
        _ edit: (inout WorkingMemory) -> Void
    ) throws -> WorkingMemory {
        var next = try readMemoryRecord(boardID: boardID) ?? WorkingMemory(
            boardID: boardID,
            repoPath: nil,
            version: expectedVersion,
            disk: "",
            cache: [],
            updatedAt: Date(),
            producedByJob: nil,
            transcriptOffsets: [:]
        )
        next.updatedAt = Date()
        edit(&next)
        return try save(next, expectedVersion: expectedVersion)
    }

    /// Removals apply after upserts, so an id in both is removed. Everything outside the cache is untouched.
    @discardableResult
    public func updateCache(
        boardID: UUID,
        upserts: [WorkingMemory.CacheEntry],
        removals: [String],
        expectedVersion: Int
    ) throws -> WorkingMemory {
        try update(boardID: boardID, expectedVersion: expectedVersion) {
            $0.applyCache(upserts: upserts, removals: removals)
        }
    }

    @discardableResult
    public func updateDisk(boardID: UUID, text: String, expectedVersion: Int) throws -> WorkingMemory {
        try update(boardID: boardID, expectedVersion: expectedVersion) {
            $0.disk = text
            $0.rebuildTranscriptionKeywords()
        }
    }

    public func deleteMemory(boardID: UUID) throws {
        try deleteMemoryRecord(boardID: boardID)
    }
}
