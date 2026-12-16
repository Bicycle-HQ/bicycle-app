import Base
import KnowledgeBase
import Foundation
import GRDB

/// Only the open board's FTS5 index, in memory, since the shared disk table reads every board's
/// pages. Same schema, MATCH and `bm25` order as the disk table. A change racing a build is applied
/// to the built index.
public final class BoardLexicalMemoryIndex: BoardLexicalCaching, @unchecked Sendable {
    private enum Change {
        case upsert([BoardChunk])
        case remove([Int64])
    }

    private let journal: Journal
    private let trace: @Sendable (String) -> Void

    private let lock = NSLock()
    private var residents: [UUID: DatabaseQueue] = [:]
    private var pending: [UUID: [Change]] = [:]
    private var buildsInFlight: [UUID: Int] = [:]
    private var generations: [UUID: Int] = [:]

    public init(journal: Journal, trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.journal = journal
        self.trace = trace
    }

    public func preload(boardID: UUID) {
        lock.lock()
        let generation = generations[boardID, default: 0]
        if residents[boardID] != nil || buildsInFlight[boardID] == generation {
            lock.unlock()
            return
        }
        buildsInFlight[boardID] = generation
        pending[boardID] = []
        lock.unlock()

        let clock = ContinuousClock()
        var built: (index: DatabaseQueue, chunks: Int, read: Duration, build: Duration)?
        var failure: (any Error)?
        do {
            var mark = clock.now
            let rows = try journal.boardLexicalRows(boardID: boardID)
            let read = clock.now - mark
            mark = clock.now
            let index = try Self.build(rows)
            built = (index, rows.count, read, clock.now - mark)
        } catch {
            failure = error
        }

        var line: String?
        lock.lock()
        // A build discarded by `invalidate` touches nothing: a newer build may own the pending changes.
        if generations[boardID, default: 0] == generation {
            let changes = pending.removeValue(forKey: boardID) ?? []
            buildsInFlight[boardID] = nil
            if let built {
                do {
                    try Self.apply(changes, to: built.index)
                    residents[boardID] = built.index
                    line = "board retrieval keyword index built board=\(boardID.uuidString.prefix(8)) "
                        + "chunks=\(built.chunks) read=\(Self.ms(built.read)) build=\(Self.ms(built.build))"
                } catch {
                    failure = error
                }
            }
        }
        lock.unlock()
        if let line { trace(line) }
        if let failure {
            trace("board retrieval keyword index build failed board=\(boardID.uuidString.prefix(8)); "
                  + "keyword lane off — \(failure.localizedDescription)")
        }
    }

    public func isResident(boardID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return residents[boardID] != nil
    }

    public func tracksChanges(boardID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return residents[boardID] != nil || buildsInFlight[boardID] != nil
    }

    public func upsert(boardID: UUID, chunks: [BoardChunk]) {
        guard !chunks.isEmpty else { return }
        change(boardID: boardID, .upsert(chunks))
    }

    public func remove(boardID: UUID, ids: [Int64]) {
        guard !ids.isEmpty else { return }
        change(boardID: boardID, .remove(ids))
    }

    public func release(boardID: UUID) {
        invalidate(boardID: boardID)
    }

    public func invalidate(boardID: UUID) {
        lock.lock()
        residents[boardID] = nil
        pending[boardID] = nil
        buildsInFlight[boardID] = nil
        generations[boardID, default: 0] += 1
        lock.unlock()
    }

    public func lexicalChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64]? {
        lock.lock()
        let index = residents[boardID]
        lock.unlock()
        guard let index else { return nil }
        guard limit > 0, let match = Journal.memoryMatch(query) else { return [] }
        return try index.read { db in
            try Int64.fetchAll(db, sql: """
            SELECT rowid FROM chunks_fts WHERE chunks_fts MATCH ?
            ORDER BY bm25(chunks_fts, 2.0, 1.0), rowid
            LIMIT ?
            """, arguments: [match, limit])
        }
    }

    // MARK: - Private

    /// Under the lock so a change never slips between a build's pending list and residency. A failed change drops the index.
    private func change(boardID: UUID, _ change: Change) {
        var failure: (any Error)?
        lock.lock()
        if let index = residents[boardID] {
            do {
                try Self.apply([change], to: index)
            } catch {
                failure = error
                residents[boardID] = nil
                generations[boardID, default: 0] += 1
            }
        } else if buildsInFlight[boardID] != nil {
            pending[boardID]?.append(change)
        }
        lock.unlock()
        if let failure {
            trace("board retrieval keyword index write failed board=\(boardID.uuidString.prefix(8)); "
                  + "keyword lane off — \(failure.localizedDescription)")
        }
    }

    private static func build(_ rows: [BoardLexicalRow]) throws -> DatabaseQueue {
        let index = try DatabaseQueue()
        try index.write { db in
            try db.execute(sql: """
            CREATE VIRTUAL TABLE chunks_fts USING fts5(
                title, text, tokenize = 'porter unicode61'
            )
            """)
            let insert = try db.makeStatement(sql: "INSERT INTO chunks_fts (rowid, title, text) VALUES (?, ?, ?)")
            for row in rows { try insert.execute(arguments: [row.id, row.title, row.text]) }
            try db.execute(sql: "INSERT INTO chunks_fts (chunks_fts) VALUES ('optimize')")
        }
        return index
    }

    private static func apply(_ changes: [Change], to index: DatabaseQueue) throws {
        guard !changes.isEmpty else { return }
        try index.write { db in
            let delete = try db.makeStatement(sql: "DELETE FROM chunks_fts WHERE rowid = ?")
            let insert = try db.makeStatement(sql: "INSERT INTO chunks_fts (rowid, title, text) VALUES (?, ?, ?)")
            for change in changes {
                switch change {
                case let .upsert(chunks):
                    for chunk in chunks {
                        try delete.execute(arguments: [chunk.id])
                        try insert.execute(arguments: [chunk.id, chunk.title, chunk.text])
                    }
                case let .remove(ids):
                    for id in ids { try delete.execute(arguments: [id]) }
                }
            }
        }
    }

    private static func ms(_ duration: Duration) -> String {
        String(format: "%.1fms", BoardRetrievalTiming.milliseconds(duration))
    }
}

struct BoardLexicalRow {
    let id: Int64
    let title: String
    let text: String
}

extension Journal {
    func boardLexicalRows(boardID: UUID) throws -> [BoardLexicalRow] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id, title, text FROM board_chunks WHERE boardID = ? ORDER BY id",
                             arguments: [boardID.uuidString]).map { row in
                BoardLexicalRow(id: row["id"], title: row["title"], text: row["text"])
            }
        }
    }
}
