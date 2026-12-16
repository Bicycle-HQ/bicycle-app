import Base
import KnowledgeBase
import Foundation
import GRDB

extension Journal: BoardMemoryStore {
    public func storeBoardMemories(_ memories: [BoardMemory], boardID: UUID, runID: UUID) throws {
        let records = Array(memories.compactMap(\.validated).prefix(BoardMemory.maxRecordsPerAnswer))
        guard !records.isEmpty else { return }
        try queue.write { db in
            let key = boardID.uuidString
            guard try !Self.memoryBoardDeleted(db, key: key) else { return }
            for source in Set(records.map(\.source)) {
                try db.execute(sql: "DELETE FROM board_memories WHERE boardID = ? AND source = ?", arguments: [key, source])
            }
            var seen = Set<[String]>()
            let recordedAt = Date().timeIntervalSince1970
            for memory in records {
                guard seen.insert([memory.source, memory.text, memory.locator]).inserted else { continue }
                try db.execute(sql: """
                INSERT INTO board_memories (boardID, runID, source, title, text, locator, recordedAt)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [key, runID.uuidString, memory.source, memory.title, memory.text, memory.locator, recordedAt])
            }
        }
    }

    public func searchBoardMemories(boardID: UUID, query: String, limit: Int) throws -> [BoardMemory] {
        guard limit > 0, let match = Self.memoryMatch(query) else { return [] }
        return try queue.read { db in
            let key = boardID.uuidString
            guard try !Self.memoryBoardDeleted(db, key: key) else { return [] }
            return try Row.fetchAll(db, sql: """
            SELECT source, title, text, locator, recordedAt FROM board_memories
            WHERE boardID = ? AND board_memories MATCH ?
            ORDER BY bm25(board_memories, 0, 0, 0, 2, 1, 0, 0) LIMIT ?
            """, arguments: [key, match, min(limit, 5)]).map { row in
                BoardMemory(source: row["source"], title: row["title"], text: row["text"],
                            locator: row["locator"], recordedAt: Date(timeIntervalSince1970: row["recordedAt"]))
            }
        }
    }

    static func memoryBoardDeleted(_ db: Database, key: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
        SELECT EXISTS(SELECT 1 FROM board_memory_deleted WHERE boardID = ?)
            OR EXISTS(SELECT 1 FROM events WHERE boardID = ? AND kind = 'boardDeleted')
        """, arguments: [key, key]) ?? false
    }

    /// Speech is literal words, never FTS syntax; stop words keep "the" from matching every source.
    static func memoryMatch(_ query: String) -> String? {
        let stop: Set<String> = ["a", "an", "and", "are", "as", "at", "be", "been", "but", "by", "can", "could",
            "did", "do", "does", "for", "from", "had", "has", "have", "he", "her", "his", "how", "i", "if", "in",
            "is", "it", "its", "me", "my", "not", "of", "on", "or", "our", "s", "say", "said", "she", "should",
            "so", "some", "t", "tell", "than", "that", "the", "their", "them", "there", "these", "they", "this",
            "those", "to", "us", "was", "we", "were", "what", "when", "where", "which", "who", "why", "will",
            "with", "would", "you", "your"]
        var seen = Set<String>()
        let words = query.prefix(2_000).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stop.contains($0) && seen.insert($0).inserted }.prefix(16)
        guard !words.isEmpty else { return nil }
        return words.map { "\"\($0)\"" }.joined(separator: " OR ")
    }
}
