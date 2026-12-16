import Base
import Foundation
import GRDB

// One row per board, the tasks as JSON, rewritten whole on every change.

extension Journal: BoardTaskLedger {

    private static let tasksEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()
    private static let tasksDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    /// None when there is no row or a standing tombstone.
    public func readBoardTasks(boardID: UUID) throws -> [BoardTask] {
        let json: String? = try queue.read { db in
            try String.fetchOne(db, sql: """
            SELECT tasks FROM board_tasks WHERE boardID = ? \
            AND NOT EXISTS (SELECT 1 FROM events WHERE kind = 'boardDeleted' AND events.boardID = board_tasks.boardID)
            """, arguments: [boardID.uuidString])
        }
        guard let json else { return [] }
        return try Self.tasksDecoder.decode([BoardTask].self, from: Data(json.utf8))
    }

    public func writeBoardTasks(_ tasks: [BoardTask], boardID: UUID) throws {
        let json = String(decoding: try Self.tasksEncoder.encode(tasks), as: UTF8.self)
        try queue.write { db in
            try db.execute(sql: """
            INSERT OR REPLACE INTO board_tasks (boardID, tasks, updatedAt) VALUES (?, ?, ?)
            """, arguments: [boardID.uuidString, json, Date()])
        }
    }
}
