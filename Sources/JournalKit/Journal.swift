import AssemblyCore
import Base
import KnowledgeBase
import Runtime
import Work
import Foundation
import GRDB
import Synchronization

/// One SQLite file with an append-only `events` table; cards and open-dispatch views are folded
/// from it on read, so there is no second copy to drift.
public final class Journal: Sendable {
    /// Shared with the activity ledger: a second writer on the file means `database is locked`. On
    /// disk a `DatabasePool` (WAL) so retrieval reads do not wait on index writes.
    let queue: any DatabaseWriter
    private let userTurnObserver = Mutex<(@Sendable (UUID) -> Void)?>(nil)

    /// Called with the board after each person's turn is written, on the writer's thread.
    public func observeUserTurns(_ observer: @escaping @Sendable (UUID) -> Void) {
        userTurnObserver.withLock { $0 = observer }
    }

    public static func inMemory() throws -> Journal {
        try Journal(queue: DatabaseQueue())
    }

    public convenience init(path: String) throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try self.init(queue: DatabasePool(path: path))
    }

    init(queue: any DatabaseWriter) throws {
        self.queue = queue
        try Self.migrator.migrate(queue)
    }

    /// The only place the schema is defined. Append new migrations; never edit one that has run.
    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1-events") { db in
            try db.create(table: "events") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("at", .double).notNull()
                t.column("sessionID", .text).notNull().indexed()
                t.column("boardID", .text).indexed()
                // Denormalised so SQL can filter by kind without decoding payloads.
                t.column("kind", .text).notNull()
                // Denormalised so the cards view can group in SQL.
                t.column("cardID", .text).indexed()
                // The columns above index this; they never carry their own meaning.
                t.column("payload", .blob).notNull()
            }
        }
        // A second table: `events` is replayed whole at every board open and never deleted from.
        m.registerMigration("v2-activity") { db in
            try db.create(table: "activity") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("at", .double).notNull()
                t.column("boardID", .text).notNull().indexed()
                t.column("sessionID", .text).notNull()
                t.column("runID", .text).notNull().indexed()
                t.column("islandID", .text).notNull()
                // Denormalised so the per-run cap counts tool calls in SQL.
                t.column("kind", .text).notNull()
                // Lets a capped-out call drop its result in the same statement; an orphaned result would replay as an error.
                t.column("toolUseID", .text)
                t.column("payload", .blob).notNull()
            }
        }
        // Nullable, never backfilled: older rows never recorded a repository.
        m.registerMigration("v3-signal-repo-path") { db in
            try db.alter(table: "events") { t in
                t.add(column: "repoPath", .text)
            }
            try db.create(index: "events_on_repoPath", on: "events", columns: ["repoPath"])
        }
        // Partial index: `repoPath` is NULL on all but comprehension signals, so a full index taxed every append.
        m.registerMigration("v4-signal-repo-path-partial") { db in
            try db.drop(index: "events_on_repoPath")
            try db.execute(sql: """
            CREATE INDEX events_on_repoPath_present ON events(repoPath) WHERE repoPath IS NOT NULL
            """)
        }
        // Own table: the memory is rewritten whole on every save, and `events` is never edited.
        m.registerMigration("v5-working-memory") { db in
            try db.create(table: "working_memory") { t in
                t.column("boardID", .text).primaryKey()
                t.column("version", .integer).notNull()
                t.column("memory", .text).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
        }
        m.registerMigration("v6-board-memory") { db in
            try db.execute(sql: """
            CREATE VIRTUAL TABLE board_memories USING fts5(
                boardID UNINDEXED, runID UNINDEXED, source UNINDEXED,
                title, text, locator UNINDEXED, recordedAt UNINDEXED,
                tokenize = 'porter unicode61'
            )
            """)
            try db.execute(sql: "CREATE TABLE board_memory_deleted (boardID TEXT PRIMARY KEY NOT NULL)")
        }
        // The vector is tagged with its embedder revision so a new revision re-embeds instead of comparing across spaces.
        m.registerMigration("v7-board-retrieval") { db in
            try db.execute(sql: """
            CREATE TABLE board_chunks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                boardID TEXT NOT NULL,
                sourceID TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                kind TEXT NOT NULL,
                provenance TEXT NOT NULL,
                title TEXT NOT NULL,
                locator TEXT NOT NULL,
                text TEXT NOT NULL,
                contentHash TEXT NOT NULL,
                recordedAt REAL NOT NULL,
                updatedAt REAL NOT NULL,
                embeddingRevision TEXT,
                embeddingDimension INTEGER,
                vector BLOB,
                UNIQUE (boardID, sourceID, ordinal)
            )
            """)
            try db.execute(sql: "CREATE INDEX board_chunks_on_board_revision ON board_chunks(boardID, embeddingRevision)")
            try db.execute(sql: """
            CREATE VIRTUAL TABLE board_chunks_fts USING fts5(
                title, text, tokenize = 'porter unicode61'
            )
            """)
        }
        // The row is the source of truth; the Markdown file beside it is rewritten from here.
        m.registerMigration("v8-board-documents") { db in
            try db.execute(sql: """
            CREATE TABLE board_documents (
                boardID TEXT NOT NULL,
                kind TEXT NOT NULL,
                docID TEXT NOT NULL,
                title TEXT NOT NULL,
                markdown TEXT NOT NULL,
                jobID TEXT,
                createdAt REAL NOT NULL,
                updatedAt REAL NOT NULL,
                PRIMARY KEY (boardID, kind, docID)
            )
            """)
        }
        // SHA-256 of the embedder's input text, so an already-embedded text reuses its vector.
        m.registerMigration("v9-board-chunk-embedding-key") { db in
            try db.alter(table: "board_chunks") { t in
                t.add(column: "embeddingKey", .text)
            }
            try db.execute(sql: """
            CREATE INDEX board_chunks_on_embedding_key ON board_chunks(embeddingKey, embeddingRevision)
            """)
            let key = DatabaseFunction("canvas_embedding_key", argumentCount: 2, pure: true) { values in
                let title = String.fromDatabaseValue(values[0]) ?? ""
                let text = String.fromDatabaseValue(values[1]) ?? ""
                return BoardChunk.embeddingKey(title: title, text: text)
            }
            db.add(function: key)
            try db.execute(sql: "UPDATE board_chunks SET embeddingKey = canvas_embedding_key(title, text)")
            db.remove(function: key)
        }
        // Deletes everything indexed except job records.
        m.registerMigration("v10-index-reset") { db in
            try db.execute(sql: "DELETE FROM board_chunks")
            try db.execute(sql: "DELETE FROM board_chunks_fts")
            try db.execute(sql: "DELETE FROM board_documents WHERE kind IN ('understanding', 'anticipated')")
            try db.execute(sql: """
            CREATE TABLE board_index_boards (
                boardID TEXT PRIMARY KEY NOT NULL,
                createdAt REAL NOT NULL
            )
            """)
        }
        // Granite is the only embedder: every earlier chunk, FTS row and vector is deleted.
        m.registerMigration("v11-granite-index-reset") { db in
            try db.execute(sql: "DELETE FROM board_chunks")
            try db.execute(sql: "DELETE FROM board_chunks_fts")
        }
        // One row per board, rewritten whole as `working_memory` is.
        m.registerMigration("v12-board-tasks") { db in
            try db.create(table: "board_tasks") { t in
                t.column("boardID", .text).primaryKey()
                t.column("tasks", .text).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
        }
        // Workflows are global, one row per name, case-insensitively unique.
        m.registerMigration("v13-workflows") { db in
            try db.create(table: "workflows") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull().unique().collate(.nocase)
                t.column("plan", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
        }
        return m
    }

    // MARK: - Append

    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    @discardableResult
    public func append(_ event: JournalEvent) throws -> JournalEvent {
        let payload = try Self.encoder.encode(event.kind)
        let id: Int64 = try queue.write { db in
            try db.execute(
                sql: """
                INSERT INTO events (at, sessionID, boardID, kind, cardID, repoPath, payload) \
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [event.at.timeIntervalSince1970, event.sessionID, event.boardID?.uuidString,
                            event.kind.discriminator, event.kind.cardID?.uuidString,
                            event.kind.repoPath, payload]
            )
            return db.lastInsertedRowID
        }
        if let boardID = event.boardID, event.kind.isUserTurn {
            userTurnObserver.withLock { $0 }?(boardID)
        }
        var recorded = event
        recorded.id = id
        return recorded
    }

    // MARK: - Read

    /// In SQL to avoid a second round trip; covers a crash between `purge`'s tombstone and its delete.
    private static let notOnADeletedBoard = """
    (events.boardID IS NULL OR NOT EXISTS (SELECT 1 FROM events AS tomb \
    WHERE tomb.kind = 'boardDeleted' AND tomb.boardID = events.boardID))
    """

    /// For product analytics, read once at launch off the main thread.
    public func canvasObjectCount() throws -> Int {
        try queue.read { db in
            let created = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM events WHERE kind = 'canvasObjectCreated'
            """) ?? 0
            let deleted = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM events WHERE kind = 'canvasObjectDeleted'
            """) ?? 0
            return max(0, created - deleted)
        }
    }

    /// Undecodable rows come back `.quarantined`, not thrown.
    public func events(sessionID: String) throws -> [JournalEvent] {
        try queue.read { db in
            try Row.fetchAll(db, sql: """
            SELECT * FROM events WHERE sessionID = ? AND \(Self.notOnADeletedBoard) ORDER BY id
            """, arguments: [sessionID]).map(Self.decode)
        }
    }

    /// A board can span sessions, so this is its own query, not a filter.
    public func events(boardID: UUID) throws -> [JournalEvent] {
        try queue.read { db in
            try Row.fetchAll(db, sql: """
            SELECT * FROM events WHERE boardID = ? AND \(Self.notOnADeletedBoard) ORDER BY id
            """, arguments: [boardID.uuidString]).map(Self.decode)
        }
    }

    /// True once anything was said or drawn on the board.
    public func hasEvents(boardID: UUID) throws -> Bool {
        try queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM events WHERE boardID = ?)",
                              arguments: [boardID.uuidString]) ?? false
        }
    }

    /// The one read not scoped to a board: a question about a repository belongs to the repository.
    /// `limit` bounds rows read before `anchorKind` narrows them.
    public func signals(anchorKind: String, repoPath: String, limit: Int) throws -> [JournalEvent] {
        guard limit > 0 else { return [] }
        let rows: [JournalEvent] = try queue.read { db in
            try Row.fetchAll(db, sql: """
            SELECT * FROM events WHERE kind = 'comprehensionSignal' AND repoPath = ? \
            AND \(Self.notOnADeletedBoard) ORDER BY id DESC LIMIT ?
            """, arguments: [repoPath, limit]).map(Self.decode)
        }
        return rows.filter { event in
            if case let .comprehensionSignal(kind, _, _, _, _) = event.kind { kind == anchorKind } else { false }
        }
    }

    /// Boards whose purge did not finish. Normally empty.
    public func deletedBoardIDs() throws -> Set<UUID> {
        let ids: [String] = try queue.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT boardID FROM events WHERE kind = 'boardDeleted' AND boardID IS NOT NULL")
        }
        return Set(ids.compactMap(UUID.init(uuidString:)))
    }

    public func sessionIDs() throws -> [String] {
        try queue.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT sessionID FROM events WHERE \(Self.notOnADeletedBoard) ORDER BY sessionID")
        }
    }

    /// Never deleted.
    public func quarantined(sessionID: String) throws -> [JournalEvent] {
        try events(sessionID: sessionID).filter { if case .quarantined = $0.kind { true } else { false } }
    }

    /// Keeps the original row id and card so the fold can mark that card degraded.
    private static func decode(_ row: Row) -> JournalEvent {
        let id: Int64 = row["id"]
        let at = Date(timeIntervalSince1970: row["at"])
        let sessionID: String = row["sessionID"]
        let boardID = (row["boardID"] as String?).flatMap(UUID.init(uuidString:))
        let cardID = (row["cardID"] as String?).flatMap(UUID.init(uuidString:))
        let payload: Data = row["payload"]
        do {
            let kind = try decoder.decode(JournalEvent.Kind.self, from: payload)
            return JournalEvent(id: id, at: at, sessionID: sessionID, boardID: boardID, kind: kind)
        } catch {
            return JournalEvent(id: id, at: at, sessionID: sessionID, boardID: boardID,
                                kind: .quarantined(originalID: id, cardID: cardID, detail: "\(error)"))
        }
    }

    // MARK: - Views

    /// Uses `CanvasStore.newerFirst`'s exact tie-break: it decides which card gets `factsAbandonedAt`.
    public func cards(sessionID: String) throws -> [OutcomeCard] {
        var cards: [UUID: OutcomeCard] = [:]
        for event in try events(sessionID: sessionID) {
            switch event.kind {
            case let .extractionStarted(id, repoPath, sessionName, briefExcerpt, window, dispatchedAt, stoppedAt):
                cards[id] = OutcomeCard(id: id, sessionID: event.sessionID, repoPath: repoPath,
                                        sessionName: sessionName, briefExcerpt: briefExcerpt,
                                        window: window, dispatchedAt: dispatchedAt, stoppedAt: stoppedAt,
                                        boardID: event.boardID)
            case let .digestReady(id, digest, truncated):
                cards[id]?.state = .ready(digest)
                cards[id]?.truncated = truncated
                cards[id]?.resolvedAt = event.at
            case let .extractionFailed(id, failure):
                cards[id]?.state = .failed(failure)
                cards[id]?.resolvedAt = event.at
            case let .extractionInterrupted(id, reason):
                cards[id]?.state = .interrupted(reason)
                cards[id]?.resolvedAt = event.at
            case let .factsRecorded(id):
                cards[id]?.factsRecordedAt = event.at
            case let .factsAbandoned(id):
                cards[id]?.factsAbandonedAt = event.at
            case .dispatchSent, .correlated, .dispatchAbandoned, .turn, .spokenUserTurn, .conversationEnded, .interrupted,
                 .conversationSummary,
                 .lookupStarted, .lookupAnswered, .lookupDelivered, .lookupFailed, .lookupCancelled, .quarantined,
                 .lookupAsked, .lookupQuestionAnswered, .turnRecorded, .turnOutcome, .boardSessionSaved,
                 .canvasObjectCreated, .canvasObjectUpdated, .canvasObjectDeleted, .comprehensionSignal,
                 .guess, .boardDeleted:
                break
            }
        }
        return cards.values.sorted { lhs, rhs in
            if lhs.stoppedAt != rhs.stoppedAt { return lhs.stoppedAt > rhs.stoppedAt }
            return lhs.id.uuidString > rhs.id.uuidString
        }
    }

    /// The UI marks the card as untrusted; it is not hidden.
    public func isDegraded(cardID: UUID, sessionID: String) throws -> Bool {
        try quarantined(sessionID: sessionID).contains { if case let .quarantined(_, c, _) = $0.kind { c == cardID } else { false } }
    }

    /// Repairs by appending `extractionInterrupted`; nothing is rewritten.
    public func repairInFlight(sessionID: String, reason: String) throws {
        for card in try cards(sessionID: sessionID) where card.state == .extracting {
            try append(JournalEvent(sessionID: sessionID, boardID: card.boardID,
                                    kind: .extractionInterrupted(cardID: card.id, reason: reason)))
        }
    }

    public struct OpenDispatch: Sendable, Equatable {
        public let token: String
        public let sessionID: String
        public let brief: String
        public let transcriptOffset: UInt64
        public let sentAt: Date
    }

    public func openDispatches(sessionID: String) throws -> [OpenDispatch] {
        var open: [String: OpenDispatch] = [:]
        var order: [String] = []
        for event in try events(sessionID: sessionID) {
            switch event.kind {
            case let .dispatchSent(token, brief, offset):
                open[token] = OpenDispatch(token: token, sessionID: event.sessionID, brief: brief,
                                           transcriptOffset: offset, sentAt: event.at)
                order.append(token)
            case let .correlated(token, _, _, _), let .dispatchAbandoned(token, _):
                open[token] = nil
            default:
                break
            }
        }
        return order.compactMap { open[$0] }
    }

    // MARK: - Deleting a board

    /// Cards are keyed by session; rows without `boardID` are reached only by `purgeCards(sessionID:)`.
    private static let cardKinds = ["extractionStarted", "digestReady", "extractionFailed",
                                    "extractionInterrupted", "factsRecorded", "factsAbandoned",
                                    "correlated"]

    /// Tombstone first, then delete: a crash between them still reads as deleted. The reverse would resurrect the board.
    @discardableResult
    public func purge(boardID: UUID, sessionID: String) throws -> BoardPurge {
        try append(JournalEvent(sessionID: sessionID, boardID: boardID, kind: .boardDeleted))
        return try queue.write { db in
            let key = boardID.uuidString
            let purged = try Self.deleteBoardEvents(db, key: key)
            try Self.deleteBoardMemory(db, key: key)
            // Keep the identity so a late background completion cannot recreate evidence for this board.
            try db.execute(sql: "INSERT OR IGNORE INTO board_memory_deleted (boardID) VALUES (?)", arguments: [key])
            // Excludes the tombstone this call just wrote.
            return BoardPurge(rows: max(0, purged.rows - 1), canvasObjects: purged.canvasObjects)
        }
    }

    /// No tombstone: the board stays and keeps being written to.
    @discardableResult
    public func clear(boardID: UUID, memory: Bool) throws -> BoardPurge {
        try queue.write { db in
            let key = boardID.uuidString
            let purged = try Self.deleteBoardEvents(db, key: key)
            if memory { try Self.deleteBoardMemory(db, key: key) }
            return purged
        }
    }

    /// Rewrites the session id too, since cards are purged by session. Payloads are decoded and
    /// re-encoded, never byte-patched. Ids Canvas did not mint stay.
    @discardableResult
    public func duplicate(boardID: UUID, sessionID: String, to newBoardID: UUID,
                          sessionID newSessionID: String) throws -> BoardIDMap {
        let old = boardID.uuidString
        let new = newBoardID.uuidString
        let cardPlaceholders = Self.cardKinds.map { _ in "?" }.joined(separator: ",")
        return try queue.write { db in
            let events = try Row.fetchAll(db, sql: """
            SELECT * FROM events
            WHERE kind != 'boardDeleted' AND (boardID = ? \
            OR (boardID IS NULL AND sessionID = ? AND kind IN (\(cardPlaceholders))))
            ORDER BY id
            """, arguments: StatementArguments([old, sessionID] + Self.cardKinds))
            let activity = try Row.fetchAll(db, sql: "SELECT * FROM activity WHERE boardID = ? ORDER BY id",
                                            arguments: [old])
            let memories = try Row.fetchAll(db, sql: """
            SELECT runID, source, title, text, locator, recordedAt FROM board_memories WHERE boardID = ?
            """, arguments: [old])
            let chunks = try Row.fetchAll(db, sql: "SELECT * FROM board_chunks WHERE boardID = ? ORDER BY id",
                                          arguments: [old])
            let documents = try Row.fetchAll(db, sql: "SELECT * FROM board_documents WHERE boardID = ?",
                                             arguments: [old])

            var remap = BoardIDRemap(boardID: boardID, to: newBoardID)
            for row in events {
                if let card: String = row["cardID"] { remap.mint(uuidsIn: card) }
                if let kind = try? Self.decoder.decode(JournalEvent.Kind.self, from: row["payload"] as Data) {
                    BoardCopy.mintIDs(of: kind, into: &remap)
                }
            }
            for row in activity {
                remap.mint(uuidsIn: row["runID"] as String)
                remap.mint(objectID: row["islandID"] as String)
            }
            for row in memories { remap.mint(uuidsIn: row["runID"] as String) }

            var rowIDs: [(old: Int64, new: Int64)] = []
            for row in events {
                let original: Data = row["payload"]
                var payload = remap.rewrite(json: original)
                if let kind = try? Self.decoder.decode(JournalEvent.Kind.self, from: payload),
                   let before = try? Self.decoder.decode(JournalEvent.Kind.self, from: original) {
                    payload = try Self.encoder.encode(Self.moved(kind, before: before, rowIDs: rowIDs))
                }
                let card: String? = row["cardID"]
                try db.execute(sql: """
                INSERT INTO events (at, sessionID, boardID, kind, cardID, payload, repoPath)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [row["at"] as DatabaseValue, newSessionID, new, row["kind"] as DatabaseValue,
                                 card.map { remap.rewrite($0) }, payload, row["repoPath"] as DatabaseValue])
                rowIDs.append((row["id"], db.lastInsertedRowID))
            }
            for row in activity {
                try db.execute(sql: """
                INSERT INTO activity (at, boardID, sessionID, runID, islandID, kind, toolUseID, payload)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [row["at"] as DatabaseValue, new, newSessionID, remap.rewrite(row["runID"] as String),
                                 remap.rewrite(id: row["islandID"] as String), row["kind"] as DatabaseValue,
                                 row["toolUseID"] as DatabaseValue, remap.rewrite(json: row["payload"] as Data)])
            }
            for row in memories {
                try db.execute(sql: """
                INSERT INTO board_memories (boardID, runID, source, title, text, locator, recordedAt)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [new, remap.rewrite(row["runID"] as String), remap.rewrite(row["source"] as String),
                                 remap.rewrite(row["title"] as String), remap.rewrite(row["text"] as String),
                                 remap.rewrite(row["locator"] as String), row["recordedAt"] as DatabaseValue])
            }
            // The keyword row shares its chunk's rowid, so it is written right after the chunk.
            for row in chunks {
                let title = remap.rewrite(row["title"] as String)
                let text = remap.rewrite(row["text"] as String)
                try db.execute(sql: """
                INSERT INTO board_chunks (boardID, sourceID, ordinal, kind, provenance, title, locator, text,
                                          contentHash, recordedAt, updatedAt, embeddingRevision,
                                          embeddingDimension, vector, embeddingKey)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [new, remap.rewrite(row["sourceID"] as String), row["ordinal"] as DatabaseValue,
                                 row["kind"] as DatabaseValue, remap.rewrite(row["provenance"] as String), title,
                                 remap.rewrite(row["locator"] as String), text, row["contentHash"] as DatabaseValue,
                                 row["recordedAt"] as DatabaseValue, row["updatedAt"] as DatabaseValue,
                                 row["embeddingRevision"] as DatabaseValue, row["embeddingDimension"] as DatabaseValue,
                                 row["vector"] as DatabaseValue, BoardChunk.embeddingKey(title: title, text: text)])
                try db.execute(sql: "INSERT INTO board_chunks_fts (rowid, title, text) VALUES (?, ?, ?)",
                               arguments: [db.lastInsertedRowID, title, text])
            }
            for row in documents {
                let jobID: String? = row["jobID"]
                try db.execute(sql: """
                INSERT INTO board_documents (boardID, kind, docID, title, markdown, jobID, createdAt, updatedAt)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [new, row["kind"] as DatabaseValue, remap.rewrite(row["docID"] as String),
                                 remap.rewrite(row["title"] as String), remap.rewrite(row["markdown"] as String),
                                 jobID.map { remap.rewrite($0) }, row["createdAt"] as DatabaseValue,
                                 row["updatedAt"] as DatabaseValue])
            }
            try db.execute(sql: """
            INSERT OR IGNORE INTO board_index_boards (boardID, createdAt)
            SELECT ?, createdAt FROM board_index_boards WHERE boardID = ?
            """, arguments: [new, old])
            return remap.map
        }
    }

    /// Fields a JSON rewrite cannot settle: row ids, and the forked-from session, which is not Canvas's.
    private static func moved(_ kind: JournalEvent.Kind, before: JournalEvent.Kind,
                              rowIDs: [(old: Int64, new: Int64)]) -> JournalEvent.Kind {
        switch (kind, before) {
        case let (.conversationSummary(summary), _):
            let through = rowIDs.last { $0.old <= summary.coversThroughEventID }?.new ?? 0
            return .conversationSummary(ConversationSummary(text: summary.text, coversThroughEventID: through,
                                                            generatedAt: summary.generatedAt))
        case let (.quarantined(originalID, cardID, detail), _):
            let moved = rowIDs.first { $0.old == originalID }?.new ?? originalID
            return .quarantined(originalID: moved, cardID: cardID, detail: detail)
        case let (.lookupStarted(runID, brief, cwd, _, verb), .lookupStarted(_, _, _, parent, _)):
            return .lookupStarted(runID: runID, brief: brief, cwd: cwd, parentSessionID: parent, verb: verb)
        default:
            return kind
        }
    }

    private static func deleteBoardEvents(_ db: Database, key: String) throws -> BoardPurge {
        let canvasObjects = try Int.fetchOne(db, sql: """
        SELECT COUNT(*) FROM events WHERE boardID = ? \
        AND kind IN ('canvasObjectCreated','canvasObjectUpdated','canvasObjectDeleted')
        """, arguments: [key]) ?? 0
        try db.execute(sql: "DELETE FROM events WHERE boardID = ?", arguments: [key])
        let purged = db.changesCount
        try db.execute(sql: "DELETE FROM board_tasks WHERE boardID = ?", arguments: [key])
        return BoardPurge(rows: purged, canvasObjects: canvasObjects)
    }

    private static func deleteBoardMemory(_ db: Database, key: String) throws {
        try db.execute(sql: "DELETE FROM board_memories WHERE boardID = ?", arguments: [key])
        try db.execute(sql: """
        DELETE FROM board_chunks_fts WHERE rowid IN (SELECT id FROM board_chunks WHERE boardID = ?)
        """, arguments: [key])
        try db.execute(sql: "DELETE FROM board_chunks WHERE boardID = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM board_documents WHERE boardID = ?", arguments: [key])
    }

    /// Returns cards, not rows. A board sharing its session takes the other board's cards too.
    @discardableResult
    public func purgeCards(sessionID: String) throws -> Int {
        let count = try cards(sessionID: sessionID).count
        let placeholders = Self.cardKinds.map { _ in "?" }.joined(separator: ",")
        try queue.write { db in
            try db.execute(sql: "DELETE FROM events WHERE sessionID = ? AND kind IN (\(placeholders))",
                           arguments: StatementArguments([sessionID] + Self.cardKinds))
        }
        return count
    }

    // MARK: - Test support

    /// Test-only; no production caller.
    public func corruptLastRowForTesting() throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE events SET payload = X'00' WHERE id = (SELECT MAX(id) FROM events)")
        }
    }
}

// MARK: - Indexable columns

extension JournalEvent.Kind {
    /// Adding a case here is the only change a new event needs.
    var discriminator: String {
        switch self {
        case .dispatchSent: "dispatchSent"
        case .correlated: "correlated"
        case .dispatchAbandoned: "dispatchAbandoned"
        case .extractionStarted: "extractionStarted"
        case .digestReady: "digestReady"
        case .extractionFailed: "extractionFailed"
        case .extractionInterrupted: "extractionInterrupted"
        case .factsRecorded: "factsRecorded"
        case .factsAbandoned: "factsAbandoned"
        case .turn: "turn"
        case .spokenUserTurn: "spokenUserTurn"
        case .conversationEnded: "conversationEnded"
        case .interrupted: "interrupted"
        case .conversationSummary: "conversationSummary"
        case .lookupStarted: "lookupStarted"
        case .lookupAnswered: "lookupAnswered"
        case .lookupDelivered: "lookupDelivered"
        case .lookupFailed: "lookupFailed"
        case .lookupCancelled: "lookupCancelled"
        case .lookupAsked: "lookupAsked"
        case .lookupQuestionAnswered: "lookupQuestionAnswered"
        case .turnRecorded: "turnRecorded"
        case .turnOutcome: "turnOutcome"
        case .boardSessionSaved: "boardSessionSaved"
        case .canvasObjectCreated: "canvasObjectCreated"
        case .canvasObjectUpdated: "canvasObjectUpdated"
        case .canvasObjectDeleted: "canvasObjectDeleted"
        case .comprehensionSignal: "comprehensionSignal"
        case .guess: "guess"
        case .boardDeleted: "boardDeleted"
        case .quarantined: "quarantined"
        }
    }

    /// Only comprehension signals fill it; `extractionStarted`'s `repoPath` deliberately does not reach this column.
    var repoPath: String? {
        if case let .comprehensionSignal(_, _, _, _, repoPath) = self { repoPath } else { nil }
    }

    var isUserTurn: Bool {
        switch self {
        case .turn(.user, _, _), .spokenUserTurn: true
        default: false
        }
    }
}

// MARK: - BoardPurgeLedger

/// Declared here so `CanvasCore` stays free of SQLite.
extension Journal: BoardPurgeLedger {}

extension Journal: BoardClearLedger {}

extension Journal: BoardDuplicateLedger {}

// MARK: - DispatchLedger

extension Journal: DispatchLedger {
    public func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws {
        try append(JournalEvent(at: dispatch.dispatchedAt, sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .dispatchSent(token: dispatch.token, brief: dispatch.brief,
                                                    transcriptOffset: dispatch.transcriptOffset)))
    }

    public func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID, promptID: String, window: TurnWindow) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .correlated(token: token, cardID: cardID, promptID: promptID, window: window)))
    }

    public func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .dispatchAbandoned(token: token, reason: reason)))
    }

    /// The tracker rehydrates from this at init.
    public func openDispatches() throws -> [String: [PendingDispatch]] {
        let rows: [JournalEvent] = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM events WHERE kind IN ('dispatchSent','correlated','dispatchAbandoned')"
                             + " AND \(Self.notOnADeletedBoard) ORDER BY id")
                .map(Self.decode)
        }
        var open: [String: [String: PendingDispatch]] = [:]
        var order: [String: [String]] = [:]
        for event in rows {
            switch event.kind {
            case let .dispatchSent(token, brief, offset):
                // A close after relaunch must land in the open's scope, or one dispatch splits across two conversations.
                open[event.sessionID, default: [:]][token] = PendingDispatch(
                    brief: brief, token: token, dispatchedAt: event.at, transcriptOffset: offset,
                    boardID: event.boardID)
                order[event.sessionID, default: []].append(token)
            case let .correlated(token, _, _, _), let .dispatchAbandoned(token, _):
                open[event.sessionID]?[token] = nil
            default:
                break
            }
        }
        var out: [String: [PendingDispatch]] = [:]
        for (session, tokens) in order {
            let list = tokens.compactMap { open[session]?[$0] }
            if !list.isEmpty { out[session] = list }
        }
        return out
    }
}

// MARK: - ConversationLedger

extension Journal: ConversationLedger, TurnIDReading {
    public func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .turn(speaker: speaker, text: text)))
    }

    public func recordReply(_ scope: ConversationScope, text: String, islandIDs: [String]) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .turn(speaker: .canvas, text: text,
                                            islands: islandIDs.isEmpty ? nil : islandIDs)))
    }

    public func recordSpokenUserTurn(_ scope: ConversationScope, id: UUID, text: String) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .spokenUserTurn(id: id, text: text)))
    }

    /// Keeps the first row's identity and position with the newest revision's text.
    static func foldingSpokenTurns(_ events: [JournalEvent]) -> [JournalEvent] {
        var result: [JournalEvent] = []
        var indices: [UUID: Int] = [:]
        for event in events {
            if case let .spokenUserTurn(id, text) = event.kind {
                let index = indices[id] ?? result.count
                let original = index < result.count ? result[index] : event
                let folded = JournalEvent(id: original.id, at: original.at,
                    sessionID: original.sessionID, boardID: original.boardID,
                    kind: .turn(speaker: .user, text: text))
                if index < result.count { result[index] = folded }
                else { indices[id] = index; result.append(folded) }
            } else { result.append(event) }
        }
        return result
    }

    public func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .conversationEnded(by: by)))
    }

    public func recordInterrupted(_ scope: ConversationScope, heard: String, by: String) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .interrupted(heard: heard, by: by)))
    }

    public func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .conversationSummary(summary)))
    }

    private func scopedRows(_ scope: ConversationScope, kinds: [String], limit: Int? = nil) throws -> [JournalEvent] {
        let foldsSpeech = kinds.contains("turn")
        let queriedKinds = foldsSpeech ? kinds + ["spokenUserTurn"] : kinds
        let placeholders = queriedKinds.map { _ in "?" }.joined(separator: ",")
        let (column, key): (String, String) = switch scope {
        case let .board(id, _): ("boardID", id.uuidString)
        case let .session(id): ("sessionID", id)
        }
        var sql = "SELECT * FROM events WHERE \(column) = ? AND kind IN (\(placeholders))"
            + " AND \(Self.notOnADeletedBoard) ORDER BY id DESC"
        if let limit, !foldsSpeech { sql += " LIMIT \(limit)" }
        let rows: [JournalEvent] = try queue.read { db in
            try Row.fetchAll(db, sql: sql, arguments: StatementArguments([key] + queriedKinds)).map(Self.decode)
        }
        let ordered = Array(rows.reversed())
        let folded = foldsSpeech ? Self.foldingSpokenTurns(ordered) : ordered
        return limit.map { Array(folded.suffix($0)) } ?? folded
    }

    private static func message(_ event: JournalEvent) -> ConversationMessage? {
        guard case let .turn(speaker, text, _) = event.kind else { return nil }
        // `.agent` rows are task results, statuses and Canvas's "[Canvas] …" lines.
        switch speaker {
        case .user: return ConversationMessage(role: .user, text: text)
        case .canvas: return ConversationMessage.recorded(role: .assistant, text: text)
        // Context for the model, never its own words.
        case .agent: return ConversationMessage.recorded(role: .context, text: text)
        }
    }

    public func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] {
        try scopedRows(scope, kinds: ["turn"], limit: count).compactMap(Self.message)
    }

    public func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] {
        try scopedRows(scope, kinds: ["turn"]).compactMap(Self.message)
    }

    public func turns(_ scope: ConversationScope, since: Date) throws -> [ConversationMessage] {
        try scopedRows(scope, kinds: ["turn"]).filter { $0.at >= since }.compactMap(Self.message)
    }

    /// A spoken turn's revisions fold into one, as in `allTurns`.
    public func userTurns(_ scope: ConversationScope, since: Date) throws -> [(at: Date, text: String)] {
        try scopedRows(scope, kinds: ["turn"]).compactMap { event in
            guard event.at >= since, case let .turn(speaker, text, _) = event.kind, speaker == .user else { return nil }
            return (event.at, text)
        }
    }

    public func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? {
        guard let last = try scopedRows(scope, kinds: ["conversationSummary"], limit: 1).last,
              case let .conversationSummary(summary) = last.kind else { return nil }
        return summary
    }

    public func unsummarisedTokens(_ scope: ConversationScope) throws -> Int {
        let since = try latestSummary(scope)?.coversThroughEventID ?? 0
        return try scopedRows(scope, kinds: ["turn"])
            .filter { ($0.id ?? 0) > since }
            .compactMap(Self.message).reduce(0) { $0 + $1.estimatedTokens }
    }

    /// What a summary records as `coversThroughEventID`.
    public func newestTurnID(_ scope: ConversationScope) throws -> Int64? {
        try scopedRows(scope, kinds: ["turn"], limit: 1).last?.id
    }
}

// MARK: - LookupLedger

extension Journal: LookupLedger {
    public func recordStarted(_ scope: ConversationScope, runID: UUID, brief: String, cwd: String, parentSessionID: String?, verb: LookupVerb) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .lookupStarted(runID: runID, brief: brief, cwd: cwd,
                                                     parentSessionID: parentSessionID, verb: verb)))
    }

    public func recordAnswered(_ scope: ConversationScope, runID: UUID, answer: LookupAnswer) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .lookupAnswered(runID: runID, spoken: answer.spoken, detail: answer.detail,
                                                      costUSD: answer.costUSD, facts: answer.facts,
                                                      terms: answer.terms,
                                                      answerJSON: (try? JSONEncoder().encode(answer))
                                                          .map { String(decoding: $0, as: UTF8.self) })))
    }

    public func recordDelivered(_ scope: ConversationScope, runID: UUID) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .lookupDelivered(runID: runID)))
    }

    public func answers(boardID: UUID) throws -> [UUID: LedgerAnswer] {
        let rows: [JournalEvent] = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM events WHERE kind IN ('lookupAnswered','lookupDelivered')"
                             + " AND boardID = ? ORDER BY id", arguments: [boardID.uuidString])
                .map(Self.decode)
        }
        var answers: [UUID: LedgerAnswer] = [:]
        for event in rows {
            switch event.kind {
            case let .lookupAnswered(runID, spoken, detail, cost, facts, terms, json):
                let full = json.flatMap { try? JSONDecoder().decode(LookupAnswer.self, from: Data($0.utf8)) }
                // A row from before delivery was recorded counts as delivered, so old answers never
                // land again.
                answers[runID] = LedgerAnswer(
                    answer: full ?? LookupAnswer(spoken: spoken, detail: detail, costUSD: cost, facts: facts ?? "[]",
                                                 terms: terms ?? []),
                    delivered: full == nil)
            case let .lookupDelivered(runID):
                answers[runID]?.delivered = true
            default:
                break
            }
        }
        return answers
    }

    public func recordAsked(_ scope: ConversationScope, question: AgentQuestion) throws {
        guard let json = try? JSONEncoder().encode(question) else { return }
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .lookupAsked(runID: question.runID,
                                                   questionJSON: String(decoding: json, as: UTF8.self))))
    }

    public func recordQuestionAnswered(_ scope: ConversationScope, question: AgentQuestion) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .lookupQuestionAnswered(runID: question.runID, questionID: question.id)))
    }

    public func openQuestions(boardID: UUID) throws -> [AgentQuestion] {
        let rows: [JournalEvent] = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM events WHERE kind IN ('lookupAsked','lookupQuestionAnswered')"
                             + " AND boardID = ? ORDER BY id", arguments: [boardID.uuidString])
                .map(Self.decode)
        }
        var open: [AgentQuestion] = []
        for event in rows {
            switch event.kind {
            case let .lookupAsked(_, json):
                if let question = try? JSONDecoder().decode(AgentQuestion.self, from: Data(json.utf8)) {
                    open.append(question)
                }
            case let .lookupQuestionAnswered(_, questionID):
                open.removeAll { $0.id == questionID }
            default:
                break
            }
        }
        return open
    }

    public func recordFailed(_ scope: ConversationScope, runID: UUID, reason: String) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .lookupFailed(runID: runID, reason: reason)))
    }

    public func recordCancelled(_ scope: ConversationScope, runID: UUID) throws {
        try append(JournalEvent(sessionID: scope.sessionID, boardID: scope.boardID,
                                kind: .lookupCancelled(runID: runID)))
    }

    public func openLookups() throws -> [OpenLookup] {
        let rows: [JournalEvent] = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM events WHERE kind IN ('lookupStarted','lookupAnswered','lookupFailed','lookupCancelled')"
                             + " AND \(Self.notOnADeletedBoard) ORDER BY id")
                .map(Self.decode)
        }
        var open: [UUID: OpenLookup] = [:]
        var order: [UUID] = []
        for event in rows {
            switch event.kind {
            case let .lookupStarted(runID, brief, cwd, parent, verb):
                open[runID] = OpenLookup(runID: runID, sessionID: event.sessionID, boardID: event.boardID,
                                         brief: brief, cwd: cwd, parentSessionID: parent, verb: verb,
                                         startedAt: event.at)
                order.append(runID)
            case let .lookupAnswered(runID, _, _, _, _, _, _), let .lookupFailed(runID, _), let .lookupCancelled(runID):
                open[runID] = nil
            default:
                break
            }
        }
        return order.compactMap { open[$0] }
    }
}

// MARK: - TurnRecordLedger

extension Journal: TurnRecordLedger {
    public func recordTurn(_ record: TurnRecord) throws {
        guard let boardID = record.boardID else { return }
        var saved = record
        saved.outcomes = []
        let json = String(decoding: try Self.encoder.encode(saved), as: UTF8.self)
        try append(JournalEvent(sessionID: boardID.uuidString, boardID: boardID,
                                kind: .turnRecorded(op: record.op, json: json)))
    }

    public func recordTurnOutcome(op: UUID, boardID: UUID, outcome: TurnRecord.Outcome) throws {
        let json = String(decoding: try Self.encoder.encode(outcome), as: UTF8.self)
        try append(JournalEvent(sessionID: boardID.uuidString, boardID: boardID,
                                kind: .turnOutcome(op: op, part: outcome.part, json: json)))
    }

    public func turnRecords(boardID: UUID, last count: Int) throws -> [TurnRecord] {
        let key = boardID.uuidString
        // A turn has a row per plan version, so more rows than turns are read.
        let (recorded, outcomes): ([JournalEvent], [JournalEvent]) = try queue.read { db in
            let recorded = try Row.fetchAll(db, sql: "SELECT * FROM events WHERE kind = 'turnRecorded'"
                                            + " AND boardID = ? ORDER BY id DESC LIMIT ?",
                                            arguments: [key, count * 4]).map(Self.decode)
            guard let oldest = recorded.last?.id else { return (recorded, []) }
            let outcomes = try Row.fetchAll(db, sql: "SELECT * FROM events WHERE kind = 'turnOutcome'"
                                            + " AND boardID = ? AND id > ? ORDER BY id",
                                            arguments: [key, oldest]).map(Self.decode)
            return (recorded, outcomes)
        }
        var records: [UUID: TurnRecord] = [:]
        var order: [UUID] = []
        for event in recorded {
            guard case let .turnRecorded(op, json) = event.kind, records[op] == nil, order.count < count,
                  let record = try? Self.decoder.decode(TurnRecord.self, from: Data(json.utf8)) else { continue }
            records[op] = record
            order.append(op)
        }
        for event in outcomes {
            guard case let .turnOutcome(op, _, json) = event.kind, var record = records[op],
                  let outcome = try? Self.decoder.decode(TurnRecord.Outcome.self, from: Data(json.utf8)) else { continue }
            TurnRecords.fold(outcome, into: &record)
            records[op] = record
        }
        return order.reversed().compactMap { records[$0] }
    }
}

// MARK: - BoardSessionLedger

extension Journal: BoardSessionLedger {
    /// Only the latest row of a pack is ever read, so the board's older ones go, as a clear deletes its card rows.
    public func recordBoardSession(pack: String, board: UUID, json: String?) throws {
        let saved = try append(JournalEvent(sessionID: board.uuidString, boardID: board,
                                            kind: .boardSessionSaved(pack: pack, json: json)))
        guard let id = saved.id else { return }
        try queue.write { db in
            let older = try Row.fetchAll(db, sql: "SELECT * FROM events WHERE kind = 'boardSessionSaved'"
                                         + " AND boardID = ? AND id < ?", arguments: [board.uuidString, id])
                .map(Self.decode).filter { if case .boardSessionSaved(pack, _) = $0.kind { true } else { false } }
            for row in older { try db.execute(sql: "DELETE FROM events WHERE id = ?", arguments: [row.id]) }
        }
    }

    public func boardSession(pack: String, board: UUID) throws -> String? {
        let rows = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM events WHERE kind = 'boardSessionSaved' AND boardID = ?"
                             + " ORDER BY id DESC", arguments: [board.uuidString]).map(Self.decode)
        }
        for row in rows { if case let .boardSessionSaved(saved, json) = row.kind, saved == pack { return json } }
        return nil
    }
}
