import Base
import Foundation
import GRDB

// Workflows are global. Plans are stored as flat JSON so unknown model names are kept as written.

public struct SavedWorkflow: Sendable, Equatable {
    public var name: String
    public var plan: WorkflowPlan
    public var createdAt: Date
    public var updatedAt: Date
}

extension Journal {

    private static let workflowEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    /// Replaces a same-name workflow in any case; a replaced row keeps its created stamp.
    public func saveWorkflow(_ plan: WorkflowPlan, name: String) throws {
        var named = plan
        named.name = name
        let json = String(decoding: try Self.workflowEncoder.encode(named), as: UTF8.self)
        let now = Date()
        try queue.write { db in
            try db.execute(sql: """
            INSERT INTO workflows (name, plan, createdAt, updatedAt) VALUES (?, ?, ?, ?) \
            ON CONFLICT(name) DO UPDATE SET name = excluded.name, plan = excluded.plan, updatedAt = excluded.updatedAt
            """, arguments: [name, json, now, now])
        }
    }

    /// A row whose plan no longer decodes is left out.
    public func savedWorkflows() throws -> [SavedWorkflow] {
        let rows = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT name, plan, createdAt, updatedAt FROM workflows ORDER BY name COLLATE NOCASE")
        }
        return rows.compactMap(Self.savedWorkflow)
    }

    /// Case-insensitive.
    public func savedWorkflow(named name: String) throws -> SavedWorkflow? {
        let row = try queue.read { db in
            try Row.fetchOne(db, sql: "SELECT name, plan, createdAt, updatedAt FROM workflows WHERE name = ?",
                             arguments: [name])
        }
        return row.flatMap(Self.savedWorkflow)
    }

    @discardableResult
    public func deleteSavedWorkflow(named name: String) throws -> Bool {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM workflows WHERE name = ?", arguments: [name])
            return db.changesCount > 0
        }
    }

    private static func savedWorkflow(_ row: Row) -> SavedWorkflow? {
        let json: String = row["plan"]
        guard let plan = try? JSONDecoder().decode(WorkflowPlan.self, from: Data(json.utf8)) else { return nil }
        return SavedWorkflow(name: row["name"], plan: plan, createdAt: row["createdAt"], updatedAt: row["updatedAt"])
    }
}
