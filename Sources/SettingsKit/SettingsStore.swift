import Runtime
import Foundation
import GRDB

/// ASR, TTS, voice LLM, authoring LLM and background agent each own a config. `app` holds the rest.
public enum SettingsDomain: String, Sendable, Equatable, CaseIterable, Codable {
    case asr
    case tts
    case voiceLLM
    case authoringLLM
    case agent
    case app
}

/// One row per setting, so a pane writes only the keys it names. Not the journal, which holds board
/// facts only. Values are text, so a new setting needs no migration.
public final class SettingsStore: Sendable {

    let queue: DatabaseQueue

    public static var defaultPath: String {
        SupportDirectories.supportDirectory.appendingPathComponent("settings.sqlite").path
    }

    public static func inMemory() throws -> SettingsStore {
        try SettingsStore(queue: DatabaseQueue())
    }

    public convenience init(path: String) throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try self.init(queue: DatabaseQueue(path: path))
    }

    private init(queue: DatabaseQueue) throws {
        self.queue = queue
        try Self.migrator.migrate(queue)
    }

    /// Append new migrations; never edit one.
    private static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1-settings") { db in
            try db.create(table: "settings") { t in
                // Composite key: two domains may use the same key name.
                t.column("domain", .text).notNull()
                t.column("key", .text).notNull()
                t.column("value", .text).notNull()
                // For a future sync to resolve two devices' writes; nothing reads it yet.
                t.column("updatedAt", .double).notNull()
                t.primaryKey(["domain", "key"])
            }
        }
        return m
    }

    // MARK: - Writing

    public func set(_ domain: SettingsDomain, _ key: String, _ value: String) throws {
        try queue.write { db in
            try db.execute(
                sql: """
                INSERT INTO settings (domain, key, value, updatedAt)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(domain, key) DO UPDATE SET value = excluded.value,
                                                       updatedAt = excluded.updatedAt
                """,
                arguments: [domain.rawValue, key, value, Date().timeIntervalSince1970]
            )
        }
    }

    public func set(_ domain: SettingsDomain, _ key: String, _ value: Int) throws {
        try set(domain, key, String(value))
    }

    /// `"true"`/`"false"` so the table reads clearly in `sqlite3`.
    public func set(_ domain: SettingsDomain, _ key: String, _ value: Bool) throws {
        try set(domain, key, value ? "true" : "false")
    }

    /// Still one row per entry; never blanks keys that are not listed.
    public func setAll(_ values: [(SettingsDomain, String, String)]) throws {
        let now = Date().timeIntervalSince1970
        try queue.write { db in
            for (domain, key, value) in values {
                try db.execute(
                    sql: """
                    INSERT INTO settings (domain, key, value, updatedAt)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(domain, key) DO UPDATE SET value = excluded.value,
                                                           updatedAt = excluded.updatedAt
                    """,
                    arguments: [domain.rawValue, key, value, now]
                )
            }
        }
    }

    public func remove(_ domain: SettingsDomain, _ key: String) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM settings WHERE domain = ? AND key = ?",
                           arguments: [domain.rawValue, key])
        }
    }

    // MARK: - Reading

    public func string(_ domain: SettingsDomain, _ key: String) throws -> String? {
        try queue.read { db in
            try String.fetchOne(
                db, sql: "SELECT value FROM settings WHERE domain = ? AND key = ?",
                arguments: [domain.rawValue, key])
        }
    }

    /// Nil, not zero, for unparsable text: zero is a value somebody could have chosen.
    public func int(_ domain: SettingsDomain, _ key: String) throws -> Int? {
        guard let raw = try string(domain, key) else { return nil }
        return Int(raw.trimmingCharacters(in: .whitespaces))
    }

    public func bool(_ domain: SettingsDomain, _ key: String) throws -> Bool? {
        guard let raw = try string(domain, key) else { return nil }
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }

    public func all(_ domain: SettingsDomain) throws -> [String: String] {
        try queue.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT key, value FROM settings WHERE domain = ?",
                arguments: [domain.rawValue])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["key"], $0["value"]) })
        }
    }

    public func everything() throws -> [SettingsDomain: [String: String]] {
        try queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT domain, key, value FROM settings")
            var out: [SettingsDomain: [String: String]] = [:]
            for row in rows {
                // An unknown domain is skipped, so a file from a newer build still loads.
                guard let domain = SettingsDomain(rawValue: row["domain"]) else { continue }
                out[domain, default: [:]][row["key"]] = row["value"]
            }
            return out
        }
    }

    public func isEmpty() throws -> Bool {
        try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM settings") == 0
        }
    }
}
