import KnowledgeBase
import Foundation
import GRDB

// Storage only; load, carry-over and seed semantics are in CanvasCore's `WorkingMemoryStore` extension.

extension Journal {

    private static let memoryEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private static let memoryDecoder = JSONDecoder()

    /// A board with a standing tombstone reads as having none.
    public func readWorkingMemory(boardID: UUID) throws -> WorkingMemory? {
        let json: String? = try queue.read { db in
            try String.fetchOne(db, sql: """
            SELECT memory FROM working_memory WHERE boardID = ? \
            AND NOT EXISTS (SELECT 1 FROM events WHERE kind = 'boardDeleted' AND events.boardID = working_memory.boardID)
            """, arguments: [boardID.uuidString])
        }
        guard let json else { return nil }
        do {
            return try Self.memoryDecoder.decode(WorkingMemory.self, from: Data(json.utf8))
        } catch {
            throw WorkingMemoryStoreError.unreadable(boardID: boardID, detail: error.localizedDescription)
        }
    }

    /// Version read and write share one transaction, so two writers on the same version cannot both succeed. No row is version 0.
    public func writeWorkingMemory(_ memory: WorkingMemory, expectedVersion: Int) throws {
        let boardID = memory.boardID
        let json: String
        do {
            json = String(decoding: try Self.memoryEncoder.encode(memory), as: UTF8.self)
        } catch {
            throw WorkingMemoryStoreError.writeFailed(boardID: boardID, detail: error.localizedDescription)
        }
        try queue.write { db in
            let found = try Int.fetchOne(db, sql: "SELECT version FROM working_memory WHERE boardID = ?",
                                         arguments: [boardID.uuidString]) ?? 0
            guard found == expectedVersion else {
                throw WorkingMemoryStoreError.staleVersion(boardID: boardID, expected: expectedVersion, found: found)
            }
            try db.execute(sql: """
            INSERT OR REPLACE INTO working_memory (boardID, version, memory, updatedAt) VALUES (?, ?, ?, ?)
            """, arguments: [boardID.uuidString, memory.version, json, memory.updatedAt])
        }
    }

    public func deleteWorkingMemory(boardID: UUID) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM working_memory WHERE boardID = ?", arguments: [boardID.uuidString])
        }
    }
}

/// `sessionFacts` is where a board with no row is carried over from.
public struct JournalWorkingMemoryStore: WorkingMemoryStore {
    public let journal: Journal
    public let sessionFacts: FactStore

    public init(journal: Journal, sessionFacts: FactStore = FactStore()) {
        self.journal = journal
        self.sessionFacts = sessionFacts
    }

    public func readMemoryRecord(boardID: UUID) throws -> WorkingMemory? {
        try journal.readWorkingMemory(boardID: boardID)
    }

    public func writeMemoryRecord(_ memory: WorkingMemory, expectedVersion: Int) throws {
        try journal.writeWorkingMemory(memory, expectedVersion: expectedVersion)
    }

    public func deleteMemoryRecord(boardID: UUID) throws {
        try journal.deleteWorkingMemory(boardID: boardID)
    }
}
