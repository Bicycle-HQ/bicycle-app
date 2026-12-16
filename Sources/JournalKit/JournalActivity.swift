import Base
import Work
import Foundation
import GRDB

// The `activity` table is declared in `Journal.swift`'s migrator; it shares that connection.

extension Journal: BoardActivityLedger {

    private static let activityEncoder = JSONEncoder()
    private static let activityDecoder = JSONDecoder()

    /// Matches the card's own fold limit: storing more would store what nothing renders.
    static var activityCap: Int { ActivityFact.maxSteps }

    // MARK: - Write

    /// The cap is applied once per batch, not per row.
    public func record(_ appends: [ActivityAppend]) throws {
        guard !appends.isEmpty else { return }
        try queue.write { db in
            for append in appends {
                let payload = try Self.activityEncoder.encode(append.fact)
                try db.execute(
                    sql: """
                    INSERT INTO activity (at, boardID, sessionID, runID, islandID, kind, toolUseID, payload)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [append.at.timeIntervalSince1970, append.boardID.uuidString,
                                append.sessionID, append.runID.uuidString, append.islandID,
                                append.fact.discriminator, append.fact.toolUseID, payload]
                )
            }
            let touched = Set(appends.compactMap { append -> String? in
                if case .toolUse = append.fact { append.runID.uuidString } else { nil }
            })
            for runID in touched { try Self.trim(db, runID: runID) }
        }
    }

    /// `LIMIT -1 OFFSET n` selects everything after the newest n. Calls with no id are never trimmed: nothing keys their companions.
    private static func trim(_ db: Database, runID: String) throws {
        try db.execute(
            sql: """
            DELETE FROM activity WHERE runID = ? AND toolUseID IS NOT NULL AND toolUseID IN (
                SELECT toolUseID FROM activity
                WHERE runID = ? AND kind = 'toolUse' AND toolUseID IS NOT NULL
                ORDER BY id DESC LIMIT -1 OFFSET ?
            )
            """,
            arguments: [runID, runID, activityCap]
        )
    }

    // MARK: - Read

    /// Undecodable rows are dropped, not quarantined: an activity row costs one line of scrollback, not board state.
    public func events(runID: UUID) throws -> [ActivityRecord] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM activity WHERE runID = ? ORDER BY id",
                             arguments: [runID.uuidString]).compactMap(Self.decodeActivity)
        }
    }

    /// Reads every row in one indexed scan rather than a query per run.
    public func runs(boardID: UUID) throws -> [ActivityRun] {
        let rows: [(runID: UUID, islandID: String, sessionID: String, at: Date, fact: ActivityFact)] =
            try queue.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM activity WHERE boardID = ? ORDER BY id",
                                 arguments: [boardID.uuidString]).compactMap { row in
                    guard let runID = UUID(uuidString: row["runID"] as String),
                          let fact = Self.decodeFact(row) else { return nil }
                    return (runID: runID, islandID: row["islandID"] as String,
                            sessionID: row["sessionID"] as String,
                            at: Date(timeIntervalSince1970: row["at"]), fact: fact)
                }
            }

        // A run with no `runStarted` row has no brief, so it is skipped rather than invented.
        var starts: [UUID: (islandID: String, sessionID: String, at: Date,
                            brief: String, verb: LookupVerb, cwd: String, result: ResultDestination?)] = [:]
        var order: [UUID] = []
        var last: [UUID: Date] = [:]
        var ends: [UUID: (rule: String, text: String)] = [:]
        for row in rows {
            last[row.runID] = row.at
            switch row.fact {
            case let .runStarted(brief, verb, cwd, _, _, result):
                guard starts[row.runID] == nil else { continue }
                starts[row.runID] = (islandID: row.islandID, sessionID: row.sessionID, at: row.at,
                                     brief: brief, verb: LookupVerb(persisted: verb) ?? HarnessRegistry.current.defaultID, cwd: cwd,
                                     result: result)
                order.append(row.runID)
            case let .runEnded(rule, text):
                ends[row.runID] = (rule: rule, text: text)
            default:
                break
            }
        }
        return order.compactMap { runID in
            guard let start = starts[runID] else { return nil }
            let end = ends[runID]
            return ActivityRun(
                runID: runID, boardID: boardID, sessionID: start.sessionID, islandID: start.islandID,
                brief: start.brief, verb: start.verb, cwd: start.cwd, startedAt: start.at,
                lastAt: last[runID] ?? start.at, rule: end?.rule, outcome: end?.text ?? "", result: start.result
            )
        }
    }

    // MARK: - Forget

    /// Does not touch working memory: Clear Board without memory must keep it.
    public func purge(boardID: UUID) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM activity WHERE boardID = ?", arguments: [boardID.uuidString])
        }
    }

    // MARK: - Decoding

    private static func decodeActivity(_ row: Row) -> ActivityRecord? {
        guard let runID = UUID(uuidString: row["runID"] as String), let fact = decodeFact(row) else { return nil }
        return ActivityRecord(runID: runID, islandID: row["islandID"] as String,
                              at: Date(timeIntervalSince1970: row["at"]), fact: fact)
    }

    private static func decodeFact(_ row: Row) -> ActivityFact? {
        let payload: Data = row["payload"]
        return try? activityDecoder.decode(ActivityFact.self, from: payload)
    }
}
