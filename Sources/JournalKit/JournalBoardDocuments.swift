import KnowledgeBase
import Foundation
import GRDB

extension Journal: BoardDocumentStore {
    public func upsertBoardDocument(_ document: BoardDocument) throws {
        try queue.write { db in
            let key = document.boardID.uuidString
            guard try !Self.memoryBoardDeleted(db, key: key) else { return }
            try Self.upsertBoardDocument(db, document)
        }
    }

    /// One transaction: all or none.
    public func applyBoardDocuments(boardID: UUID, upserting documents: [BoardDocument],
                                    removing: [BoardDocumentKind: [String]]) throws {
        try queue.write { db in
            let key = boardID.uuidString
            guard try !Self.memoryBoardDeleted(db, key: key) else { return }
            for (kind, docIDs) in removing {
                for docID in docIDs {
                    try db.execute(sql: "DELETE FROM board_documents WHERE boardID = ? AND kind = ? AND docID = ?",
                                   arguments: [key, kind.rawValue, docID])
                }
            }
            for document in documents where document.boardID == boardID {
                try Self.upsertBoardDocument(db, document)
            }
        }
    }

    private static func upsertBoardDocument(_ db: Database, _ document: BoardDocument) throws {
        try db.execute(sql: """
        INSERT INTO board_documents (boardID, kind, docID, title, markdown, jobID, createdAt, updatedAt)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (boardID, kind, docID) DO UPDATE SET
            title = excluded.title, markdown = excluded.markdown, jobID = excluded.jobID,
            updatedAt = excluded.updatedAt
        """, arguments: [document.boardID.uuidString, document.kind.rawValue, document.docID, document.title,
                         document.markdown, document.jobID, document.createdAt.timeIntervalSince1970,
                         document.updatedAt.timeIntervalSince1970])
    }

    public func boardDocuments(boardID: UUID, kind: BoardDocumentKind?) throws -> [BoardDocument] {
        try queue.read { db in
            let rows: [Row]
            if let kind {
                rows = try Row.fetchAll(db, sql: """
                SELECT * FROM board_documents WHERE boardID = ? AND kind = ? ORDER BY createdAt, docID
                """, arguments: [boardID.uuidString, kind.rawValue])
            } else {
                rows = try Row.fetchAll(db, sql: """
                SELECT * FROM board_documents WHERE boardID = ? ORDER BY createdAt, docID
                """, arguments: [boardID.uuidString])
            }
            return rows.compactMap { row in
                guard let board = UUID(uuidString: row["boardID"]),
                      let kind = BoardDocumentKind(rawValue: row["kind"]) else { return nil }
                return BoardDocument(boardID: board, docID: row["docID"], kind: kind, title: row["title"],
                                     markdown: row["markdown"], jobID: row["jobID"],
                                     createdAt: Date(timeIntervalSince1970: row["createdAt"]),
                                     updatedAt: Date(timeIntervalSince1970: row["updatedAt"]))
            }
        }
    }

    public func removeBoardDocuments(boardID: UUID, kind: BoardDocumentKind, docIDs: [String]) throws {
        guard !docIDs.isEmpty else { return }
        try queue.write { db in
            for docID in docIDs {
                try db.execute(sql: "DELETE FROM board_documents WHERE boardID = ? AND kind = ? AND docID = ?",
                               arguments: [boardID.uuidString, kind.rawValue, docID])
            }
        }
    }
}

// The knowledge base cleanup deletes module-note rows `BoardDocumentKind` no longer names.
extension Journal: LegacyBoardDocumentStore {
    public func removeLegacyBoardDocuments(kind: String, boardIDs: [UUID]?) throws -> [UUID: [String]] {
        try queue.write { db in
            let rows: [Row]
            if let boardIDs {
                guard !boardIDs.isEmpty else { return [:] }
                let keys = boardIDs.map(\.uuidString)
                let marks = Array(repeating: "?", count: keys.count).joined(separator: ", ")
                rows = try Row.fetchAll(db, sql: """
                SELECT boardID, docID FROM board_documents WHERE kind = ? AND boardID IN (\(marks))
                """, arguments: StatementArguments([kind] + keys))
                for key in keys {
                    try db.execute(sql: """
                    DELETE FROM board_chunks_fts WHERE rowid IN
                        (SELECT id FROM board_chunks WHERE boardID = ? AND kind = ?)
                    """, arguments: [key, kind])
                    try db.execute(sql: "DELETE FROM board_chunks WHERE boardID = ? AND kind = ?",
                                   arguments: [key, kind])
                    try db.execute(sql: "DELETE FROM board_documents WHERE boardID = ? AND kind = ?",
                                   arguments: [key, kind])
                }
            } else {
                rows = try Row.fetchAll(db, sql: "SELECT boardID, docID FROM board_documents WHERE kind = ?",
                                        arguments: [kind])
                try db.execute(sql: """
                DELETE FROM board_chunks_fts WHERE rowid IN (SELECT id FROM board_chunks WHERE kind = ?)
                """, arguments: [kind])
                try db.execute(sql: "DELETE FROM board_chunks WHERE kind = ?", arguments: [kind])
                try db.execute(sql: "DELETE FROM board_documents WHERE kind = ?", arguments: [kind])
            }
            var removed: [UUID: [String]] = [:]
            for row in rows {
                guard let board = UUID(uuidString: row["boardID"]) else { continue }
                removed[board, default: []].append(row["docID"])
            }
            return removed
        }
    }
}
