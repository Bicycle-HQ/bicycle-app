import Base
import KnowledgeBase
import Foundation
import GRDB

extension Journal: BoardChunkStore {
    @discardableResult
    public func upsertBoardSource(_ source: BoardRetrievalSource, chunks: [String]) throws -> Bool {
        let hash = source.contentHash
        return try queue.write { db in
            let key = source.boardID.uuidString
            guard try !Self.memoryBoardDeleted(db, key: key) else { return false }
            // Upsert by (source id, content hash): saving the same content is not a change.
            let stored = try String.fetchOne(db, sql: """
            SELECT contentHash FROM board_chunks WHERE boardID = ? AND sourceID = ? LIMIT 1
            """, arguments: [key, source.sourceID])
            guard stored != hash else { return false }
            try Self.deleteSource(db, boardKey: key, sourceID: source.sourceID)
            let now = Date().timeIntervalSince1970
            for (ordinal, text) in chunks.enumerated() {
                try db.execute(sql: """
                INSERT INTO board_chunks (boardID, sourceID, ordinal, kind, provenance, title, locator, text,
                                          contentHash, recordedAt, updatedAt, embeddingKey)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [key, source.sourceID, ordinal, source.kind.rawValue, source.provenance,
                                 source.title, source.locator, text, hash,
                                 source.recordedAt.timeIntervalSince1970, now,
                                 BoardChunk.embeddingKey(title: source.title, text: text)])
                try db.execute(sql: "INSERT INTO board_chunks_fts (rowid, title, text) VALUES (?, ?, ?)",
                               arguments: [db.lastInsertedRowID, source.title, text])
            }
            return true
        }
    }

    public func removeBoardSources(boardID: UUID, sourceIDs: [String]) throws {
        guard !sourceIDs.isEmpty else { return }
        try queue.write { db in
            for sourceID in sourceIDs {
                try Self.deleteSource(db, boardKey: boardID.uuidString, sourceID: sourceID)
            }
        }
    }

    public func boardSourceIDs(boardID: UUID, kind: BoardSourceKind) throws -> [String] {
        try queue.read { db in
            try String.fetchAll(db, sql: """
            SELECT DISTINCT sourceID FROM board_chunks WHERE boardID = ? AND kind = ? ORDER BY sourceID
            """, arguments: [boardID.uuidString, kind.rawValue])
        }
    }

    public func boardSourceContentHash(boardID: UUID, sourceID: String) throws -> String? {
        try queue.read { db in
            try String.fetchOne(db, sql: """
            SELECT contentHash FROM board_chunks WHERE boardID = ? AND sourceID = ? LIMIT 1
            """, arguments: [boardID.uuidString, sourceID])
        }
    }

    public func boardChunkIDs(boardID: UUID, sourceIDs: [String]) throws -> [Int64] {
        guard !sourceIDs.isEmpty else { return [] }
        return try queue.read { db in
            let marks = Array(repeating: "?", count: sourceIDs.count).joined(separator: ",")
            var arguments: [any DatabaseValueConvertible] = [boardID.uuidString]
            arguments += sourceIDs
            return try Int64.fetchAll(db, sql: """
            SELECT id FROM board_chunks WHERE boardID = ? AND sourceID IN (\(marks))
            """, arguments: StatementArguments(arguments))
        }
    }

    public func boardChunksNeedingEmbedding(preferring boardID: UUID?, revision: String,
                                            limit: Int, documentsFirst: Bool) throws -> [BoardChunk] {
        try boardChunksNeedingEmbedding(preferring: boardID, revision: revision, limit: limit,
                                        documentsFirst: documentsFirst, excluding: [])
    }

    /// Excluded chunks are filtered in the query so they never take a place at the head of the batch.
    public func boardChunksNeedingEmbedding(preferring boardID: UUID?, revision: String, limit: Int,
                                            documentsFirst: Bool,
                                            excluding excluded: Set<Int64>) throws -> [BoardChunk] {
        // Only the open board is embedded.
        guard let boardID else { return [] }
        return try queue.read { db in
            // Project documents first until Talk can open (it waits for half of them), then L2, since it is retrieved first.
            let groups = documentsFirst
                ? "\(Self.isDocumentSQL) DESC, \(Self.isL2SQL) DESC"
                : "\(Self.isL2SQL) DESC, \(Self.isDocumentSQL) DESC"
            let skipped = excluded.sorted()
            let exclusion = skipped.isEmpty ? ""
                : " AND id NOT IN (\(Array(repeating: "?", count: skipped.count).joined(separator: ",")))"
            var arguments: [any DatabaseValueConvertible] = [boardID.uuidString, revision]
            arguments += skipped
            arguments.append(max(1, limit))
            return try Row.fetchAll(db, sql: """
            SELECT * FROM board_chunks
            WHERE boardID = ? AND (embeddingRevision IS NULL OR embeddingRevision != ?) AND \(Self.embeddedSQL)\(exclusion)
            ORDER BY \(groups), id
            LIMIT ?
            """, arguments: StatementArguments(arguments)).compactMap(Self.chunk)
        }
    }

    public func storeBoardChunkEmbedding(chunkID: Int64, revision: String, vector: [Float]) throws {
        let blob = vector.isEmpty ? nil : vector.withUnsafeBufferPointer { Data(buffer: $0) }
        try queue.write { db in
            try db.execute(sql: """
            UPDATE board_chunks SET embeddingRevision = ?, embeddingDimension = ?, vector = ? WHERE id = ?
            """, arguments: [revision, vector.count, blob, chunkID])
        }
    }

    public func isBoardIndexed(boardID: UUID) throws -> Bool {
        try queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM board_index_boards WHERE boardID = ?)",
                              arguments: [boardID.uuidString]) ?? false
        }
    }

    public func markBoardIndexed(boardID: UUID) throws {
        try queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO board_index_boards (boardID, createdAt) VALUES (?, ?)",
                           arguments: [boardID.uuidString, Date().timeIntervalSince1970])
        }
    }

    public func storeBoardChunkEmbeddings(_ rows: [BoardChunkEmbedding], revision: String) throws {
        guard !rows.isEmpty else { return }
        try queue.write { db in
            let statement = try db.cachedStatement(sql: """
            UPDATE board_chunks SET embeddingRevision = ?, embeddingDimension = ?, vector = ?, embeddingKey = ?
            WHERE id = ?
            """)
            for row in rows {
                let blob = row.vector.isEmpty ? nil : row.vector.withUnsafeBufferPointer { Data(buffer: $0) }
                try statement.execute(arguments: [revision, row.vector.count, blob, row.embeddingKey, row.chunkID])
            }
        }
    }

    public func boardVectors(forEmbeddingKeys keys: [String], revision: String) throws -> [String: [Float]] {
        let keys = Array(Set(keys))
        guard !keys.isEmpty else { return [:] }
        return try queue.read { db in
            let marks = Array(repeating: "?", count: keys.count).joined(separator: ",")
            var arguments: [any DatabaseValueConvertible] = [revision]
            arguments += keys
            var found: [String: [Float]] = [:]
            for row in try Row.fetchAll(db, sql: """
            SELECT embeddingKey, embeddingDimension, vector FROM board_chunks
            WHERE embeddingRevision = ? AND vector IS NOT NULL AND embeddingKey IN (\(marks))
            """, arguments: StatementArguments(arguments)) {
                let key: String = row["embeddingKey"]
                guard found[key] == nil else { continue }
                let dimension: Int = row["embeddingDimension"]
                let data: Data = row["vector"]
                guard dimension > 0, data.count == dimension * MemoryLayout<Float>.size else { continue }
                found[key] = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            }
            return found
        }
    }

    public func boardEmbeddingProgress(boardID: UUID, revision: String) throws -> BoardEmbeddingProgress? {
        try queue.read { db in
            guard let row = try Row.fetchOne(db, sql: """
            SELECT COUNT(*) AS total,
                   COALESCE(SUM(embeddingRevision = ?), 0) AS embedded,
                   COALESCE(SUM(\(Self.isL2SQL)), 0) AS l2Total,
                   COALESCE(SUM(\(Self.isL2SQL) AND embeddingRevision = ?), 0) AS l2Embedded,
                   COALESCE(SUM(\(Self.isDocumentSQL)), 0) AS documentChunks,
                   COALESCE(SUM(\(Self.isDocumentSQL) AND embeddingRevision = ?), 0) AS documentChunksEmbedded
            FROM board_chunks WHERE boardID = ? AND \(Self.embeddedSQL)
            """, arguments: [revision, revision, revision, boardID.uuidString]) else { return nil }
            // A file is L2 when its chunks are, and done when every chunk is embedded at this revision.
            let files = try Row.fetchOne(db, sql: """
            SELECT COALESCE(SUM(l2), 0) AS l2Files,
                   COALESCE(SUM(l2 AND done), 0) AS l2FilesDone,
                   COALESCE(SUM(NOT l2), 0) AS docFiles,
                   COALESCE(SUM(NOT l2 AND done), 0) AS docFilesDone,
                   COALESCE(SUM(document), 0) AS documentFiles,
                   COALESCE(SUM(document AND done), 0) AS documentFilesDone
            FROM (SELECT MAX(\(Self.isL2SQL)) AS l2, MAX(\(Self.isDocumentSQL)) AS document,
                         MIN(COALESCE(embeddingRevision = ?, 0)) AS done
                  FROM board_chunks WHERE boardID = ? AND \(Self.embeddedSQL) GROUP BY sourceID)
            """, arguments: [revision, boardID.uuidString])
            return BoardEmbeddingProgress(l2Total: row["l2Total"], l2Embedded: row["l2Embedded"],
                                          total: row["total"], embedded: row["embedded"],
                                          l2Files: files?["l2Files"] ?? 0, l2FilesDone: files?["l2FilesDone"] ?? 0,
                                          docFiles: files?["docFiles"] ?? 0, docFilesDone: files?["docFilesDone"] ?? 0,
                                          documentChunks: row["documentChunks"],
                                          documentChunksEmbedded: row["documentChunksEmbedded"],
                                          documentFiles: files?["documentFiles"] ?? 0,
                                          documentFilesDone: files?["documentFilesDone"] ?? 0)
        }
    }

    /// Must agree with `BoardChunk.isL2`; a test checks every kind.
    static let isL2SQL = """
    (kind NOT IN ('\(BoardSourceKind.doc.rawValue)', '\(BoardSourceKind.workingMemory.rawValue)', \
    '\(BoardSourceKind.code.rawValue)') \
    OR (kind = '\(BoardSourceKind.doc.rawValue)' AND substr(locator, 1, \(BoardChunk.l2DocumentPrefix.count)) = '\(BoardChunk.l2DocumentPrefix)'))
    """

    /// What Talk's document share counts.
    static let isDocumentSQL = "(kind = '\(BoardSourceKind.doc.rawValue)')"

    /// Source files reach the keyword index only; never embedded or counted.
    static let embeddedSQL = "kind != '\(BoardSourceKind.code.rawValue)'"

    public func lexicalBoardChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64] {
        guard limit > 0, let match = Self.memoryMatch(query) else { return [] }
        return try timedRead { db in
            try Int64.fetchAll(db, sql: """
            SELECT c.id FROM board_chunks_fts f JOIN board_chunks c ON c.id = f.rowid
            WHERE board_chunks_fts MATCH ? AND c.boardID = ?
            ORDER BY bm25(board_chunks_fts, 2.0, 1.0), c.id
            LIMIT ?
            """, arguments: [match, boardID.uuidString, limit])
        }
    }

    public func boardChunkVectors(boardID: UUID, revision: String) throws -> BoardVectorMatrix {
        try timedRead { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, embeddingDimension, vector FROM board_chunks
            WHERE boardID = ? AND embeddingRevision = ? AND vector IS NOT NULL AND embeddingDimension > 0
            ORDER BY id
            """, arguments: [boardID.uuidString, revision])
            guard let first = rows.first else { return .empty }
            let dimension: Int = first["embeddingDimension"]
            var ids: [Int64] = []
            var values: [Float] = []
            ids.reserveCapacity(rows.count)
            values.reserveCapacity(rows.count * dimension)
            for row in rows {
                let rowDimension: Int = row["embeddingDimension"]
                let data: Data = row["vector"]
                guard rowDimension == dimension, data.count == dimension * MemoryLayout<Float>.size else { continue }
                ids.append(row["id"])
                data.withUnsafeBytes { raw in values.append(contentsOf: raw.bindMemory(to: Float.self)) }
            }
            return BoardVectorMatrix(ids: ids, dimension: dimension, values: values)
        }
    }

    public func boardChunks(ids: [Int64]) throws -> [BoardChunk] {
        guard !ids.isEmpty else { return [] }
        return try timedRead { db in
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
            return try Row.fetchAll(db, sql: "SELECT * FROM board_chunks WHERE id IN (\(marks))",
                                    arguments: StatementArguments(ids)).compactMap(Self.chunk)
        }
    }

    public func boardChunks(boardID: UUID, sourceID: String) throws -> [BoardChunk] {
        try timedRead { db in
            try Row.fetchAll(db, sql: """
            SELECT id, boardID, sourceID, ordinal, kind, provenance, title, locator, text, recordedAt
            FROM board_chunks WHERE boardID = ? AND sourceID = ? ORDER BY ordinal
            """, arguments: [boardID.uuidString, sourceID]).compactMap(Self.chunk)
        }
    }

    public func boardSourceHeads(boardID: UUID) throws -> [BoardChunk] {
        try queue.read { db in
            try Row.fetchAll(db, sql: """
            SELECT id, boardID, sourceID, ordinal, kind, provenance, title, locator, text, recordedAt
            FROM board_chunks WHERE boardID = ? AND ordinal = 0 ORDER BY sourceID
            """, arguments: [boardID.uuidString]).compactMap(Self.chunk)
        }
    }

    public func allBoardMemories(boardID: UUID) throws -> [BoardMemory] {
        try queue.read { db in
            let key = boardID.uuidString
            guard try !Self.memoryBoardDeleted(db, key: key) else { return [] }
            return try Row.fetchAll(db, sql: """
            SELECT source, title, text, locator, recordedAt FROM board_memories WHERE boardID = ? ORDER BY rowid
            """, arguments: [key]).map { row in
                BoardMemory(source: row["source"], title: row["title"], text: row["text"],
                            locator: row["locator"], recordedAt: Date(timeIntervalSince1970: row["recordedAt"]))
            }
        }
    }

    /// Connection wait time is reported to the retrieval timing probe.
    private func timedRead<T>(_ body: (Database) throws -> T) throws -> T {
        let probe = BoardRetrievalProbe.current
        let requested = ContinuousClock.now
        return try queue.read { db in
            probe?.addWait(ContinuousClock.now - requested)
            return try body(db)
        }
    }

    private static func deleteSource(_ db: Database, boardKey: String, sourceID: String) throws {
        try db.execute(sql: """
        DELETE FROM board_chunks_fts WHERE rowid IN (SELECT id FROM board_chunks WHERE boardID = ? AND sourceID = ?)
        """, arguments: [boardKey, sourceID])
        try db.execute(sql: "DELETE FROM board_chunks WHERE boardID = ? AND sourceID = ?",
                       arguments: [boardKey, sourceID])
    }

    private static func chunk(_ row: Row) -> BoardChunk? {
        guard let boardID = UUID(uuidString: row["boardID"]),
              let kind = BoardSourceKind(rawValue: row["kind"]) else { return nil }
        return BoardChunk(id: row["id"], boardID: boardID, sourceID: row["sourceID"], ordinal: row["ordinal"],
                          kind: kind, provenance: row["provenance"], title: row["title"],
                          locator: row["locator"], text: row["text"],
                          recordedAt: Date(timeIntervalSince1970: row["recordedAt"]))
    }
}
