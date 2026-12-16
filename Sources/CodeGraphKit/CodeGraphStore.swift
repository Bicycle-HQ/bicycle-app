import CodeParse
import CryptoKit
import Foundation
import GRDB
import Synchronization

public struct CodeGraphStats: Sendable, Codable, Equatable {
    public var durationMs = 0
    public var files = 0
    public var parsedFiles = 0
    public var removedFiles = 0
    /// Files tree-sitter returned no tree for; they stay in the graph empty.
    public var parseFailures = 0
    public var symbols = 0
    /// Calls and inherits; imports are counted apart.
    public var references = 0
    public var resolved = 0
    public var ambiguous = 0
    public var external = 0
    public var imports = 0
    public var resolvedImports = 0
    public var symbolEdges = 0
    public var fileEdges = 0
    public var languages: [String: Int] = [:]
    public var parsedLanguages: [String: Int] = [:]
    /// At most 50.
    public var parsedPaths: [String] = []

    public init() {}

    public var unresolved: Int { ambiguous + external }
}

public struct CodeGraphEdgeSample: Sendable {
    public let kind: String
    public let sourcePath: String
    public let sourceLine: Int
    public let sourceSymbol: String?
    public let targetName: String
    public let targetKind: String
    public let targetContainer: String?
    public let targetPath: String
    public let targetLine: Int
}

/// Incremental: only changed files are parsed and only references that may resolve differently are resolved again.
public enum CodeGraph {
    /// A different value rebuilds the file.
    static let schemaVersion = "2"

    /// Bump when parsing or resolution rules change; a graph built with other ones is rebuilt.
    static let rulesVersion = "3"

    static var parserVersion: String { sha256(Data((rulesVersion + "\n" + CodeParser.queriesText).utf8)) }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The same SHA-256 hex the repository map records.
    public static func hashes(_ paths: [String], root: URL) -> [String: String] {
        var out: [String: String] = [:]
        for path in paths {
            if let data = try? Data(contentsOf: root.appendingPathComponent(path)) { out[path] = sha256(data) }
        }
        return out
    }

    static func open(_ database: URL) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        let queue = try DatabaseQueue(path: database.path, configuration: configuration)
        try queue.write { db in
            let hasMeta = try db.tableExists("meta")
            let schema = hasMeta ? try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'schema'") : nil
            let parser = hasMeta ? try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'parser'") : nil
            if schema != schemaVersion || parser != parserVersion {
                try db.execute(sql: """
                    DROP VIEW IF EXISTS symbol_edges;
                    DROP TABLE IF EXISTS file_edges;
                    DROP TABLE IF EXISTS refs;
                    DROP TABLE IF EXISTS symbols;
                    DROP TABLE IF EXISTS files;
                    DROP TABLE IF EXISTS meta;
                    """)
                try createSchema(db)
            }
        }
        return queue
    }

    static func createSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files(
                id INTEGER PRIMARY KEY,
                path TEXT NOT NULL UNIQUE,
                hash TEXT NOT NULL,
                language TEXT NOT NULL,
                module TEXT NOT NULL,
                has_errors INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE symbols(
                id INTEGER PRIMARY KEY,
                file_id INTEGER NOT NULL,
                name TEXT NOT NULL,
                kind TEXT NOT NULL,
                container TEXT,
                line INTEGER NOT NULL,
                end_line INTEGER NOT NULL);
            CREATE INDEX symbols_file ON symbols(file_id);
            CREATE INDEX symbols_name ON symbols(name);
            -- status: 0 not yet resolved, 1 resolved, 2 ambiguous, 3 external.
            CREATE TABLE refs(
                id INTEGER PRIMARY KEY,
                file_id INTEGER NOT NULL,
                source_id INTEGER,
                name TEXT NOT NULL,
                kind TEXT NOT NULL,
                line INTEGER NOT NULL,
                qualifier TEXT,
                target_id INTEGER,
                target_file_id INTEGER,
                target_module TEXT,
                status INTEGER NOT NULL DEFAULT 0,
                dirty INTEGER NOT NULL DEFAULT 1);
            CREATE INDEX refs_file ON refs(file_id);
            CREATE INDEX refs_name ON refs(name);
            CREATE INDEX refs_target ON refs(target_id);
            CREATE INDEX refs_target_file ON refs(target_file_id);
            CREATE INDEX refs_dirty ON refs(dirty) WHERE dirty = 1;
            CREATE TABLE file_edges(
                source_file_id INTEGER NOT NULL,
                target_file_id INTEGER NOT NULL,
                weight INTEGER NOT NULL,
                PRIMARY KEY (source_file_id, target_file_id));
            CREATE VIEW symbol_edges AS
                SELECT source_id, target_id, kind, COUNT(*) AS weight FROM refs
                WHERE status = 1 AND source_id IS NOT NULL AND target_id IS NOT NULL
                GROUP BY source_id, target_id, kind;
            -- A removed symbol or file leaves the references to it dirty.
            CREATE TRIGGER symbols_gone AFTER DELETE ON symbols BEGIN
                UPDATE refs SET target_id = NULL, status = 0, dirty = 1 WHERE target_id = OLD.id;
                UPDATE refs SET source_id = NULL WHERE source_id = OLD.id;
            END;
            CREATE TRIGGER files_gone AFTER DELETE ON files BEGIN
                UPDATE refs SET target_file_id = NULL, status = 0, dirty = 1 WHERE target_file_id = OLD.id;
            END;
            """)
        try db.execute(sql: "INSERT INTO meta(key, value) VALUES ('schema', ?), ('parser', ?)",
                       arguments: [schemaVersion, parserVersion])
    }

    // MARK: - Update

    /// No syntax tree outlives its file; after a cancel what was written stays consistent.
    public static func update(root: URL, hashes: [String: String], database: URL, parallelism: Int = 2,
                              shouldContinue: @escaping @Sendable () -> Bool = { true }) throws -> CodeGraphStats {
        let started = Date()
        let queue = try open(database)
        var stats = CodeGraphStats()

        let wanted = hashes.filter { CodeGrammar.of(path: $0.key) != nil && $0.value != "missing" }
        let existing: [String: (id: Int64, hash: String)] = try queue.read { db in
            var out: [String: (Int64, String)] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, path, hash FROM files") {
                out[row["path"]] = (row["id"], row["hash"])
            }
            return out
        }
        let removed = existing.keys.filter { wanted[$0] == nil }.sorted()
        let changed = wanted.filter { existing[$0.key]?.hash != $0.value }.keys.sorted()
        let affected = Mutex<Set<String>>([])

        if !removed.isEmpty {
            try queue.write { db in
                for path in removed {
                    guard let id = existing[path]?.id else { continue }
                    let names = try String.fetchAll(db, sql: "SELECT DISTINCT name FROM symbols WHERE file_id = ?",
                                                    arguments: [id])
                    affected.withLock { $0.formUnion(names) }
                    try db.execute(sql: "DELETE FROM refs WHERE file_id = ?", arguments: [id])
                    try db.execute(sql: "DELETE FROM symbols WHERE file_id = ?", arguments: [id])
                    try db.execute(sql: "DELETE FROM files WHERE id = ?", arguments: [id])
                }
            }
        }
        stats.removedFiles = removed.count

        let next = Mutex(0)
        let failures = Mutex(0)
        let stopped = Mutex(false)
        let writeError = Mutex<(any Error)?>(nil)
        let workers = max(1, min(parallelism, changed.count))
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while true {
                let index: Int = next.withLock { value in defer { value += 1 }; return value }
                guard index < changed.count else { return }
                if stopped.withLock({ $0 }) || writeError.withLock({ $0 != nil }) { return }
                guard shouldContinue() else { stopped.withLock { $0 = true }; return }
                let path = changed[index]
                guard let grammar = CodeGrammar.of(path: path), let hash = wanted[path] else { continue }
                let parsed: ParsedCode? = autoreleasepool {
                    guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { return nil }
                    return CodeParser.parse(String(decoding: data, as: UTF8.self), grammar: grammar)
                }
                if parsed == nil { failures.withLock { $0 += 1 } }
                do {
                    let names = try queue.write { db in
                        try write(path: path, hash: hash, grammar: grammar, parsed: parsed,
                                  existingID: existing[path]?.id, db: db)
                    }
                    affected.withLock { $0.formUnion(names) }
                } catch {
                    writeError.withLock { $0 = error }
                    return
                }
            }
        }
        if let error = writeError.withLock({ $0 }) { throw error }
        if stopped.withLock({ $0 }) { throw CancellationError() }
        stats.parsedFiles = changed.count
        stats.parseFailures = failures.withLock { $0 }
        for path in changed {
            if let grammar = CodeGrammar.of(path: path) { stats.parsedLanguages[grammar.rawValue, default: 0] += 1 }
        }
        stats.parsedPaths = Array(changed.prefix(50))

        let names = affected.withLock { $0 }
        let filesMoved = !removed.isEmpty || changed.contains { existing[$0] == nil }
        try queue.write { db in
            if !names.isEmpty {
                try db.execute(sql: "CREATE TEMP TABLE IF NOT EXISTS affected(name TEXT PRIMARY KEY)")
                try db.execute(sql: "DELETE FROM affected")
                let statement = try db.makeStatement(sql: "INSERT OR IGNORE INTO affected(name) VALUES (?)")
                for name in names { try statement.execute(arguments: [name]) }
                try db.execute(sql: "UPDATE refs SET dirty = 1 WHERE dirty = 0 AND name IN (SELECT name FROM affected)")
            }
            // A file added or removed can change where an import points.
            if filesMoved { try db.execute(sql: "UPDATE refs SET dirty = 1 WHERE kind = 'import' AND dirty = 0") }
        }
        guard shouldContinue() else { throw CancellationError() }
        try CodeGraphResolver.resolve(queue)
        try queue.write { db in
            try db.execute(sql: """
                DELETE FROM file_edges;
                INSERT INTO file_edges(source_file_id, target_file_id, weight)
                SELECT source_file_id, target_file_id, SUM(weight) FROM (
                    SELECT r.file_id AS source_file_id, s.file_id AS target_file_id, COUNT(*) AS weight
                    FROM refs r JOIN symbols s ON s.id = r.target_id
                    WHERE r.status = 1 AND r.kind != 'import' AND r.file_id != s.file_id
                    GROUP BY r.file_id, s.file_id
                    UNION ALL
                    SELECT file_id, target_file_id, COUNT(*) FROM refs
                    WHERE kind = 'import' AND status = 1 AND target_file_id IS NOT NULL AND file_id != target_file_id
                    GROUP BY file_id, target_file_id)
                GROUP BY source_file_id, target_file_id;
                """)
            try db.execute(sql: "INSERT OR REPLACE INTO meta(key, value) VALUES ('updated', ?)",
                           arguments: [ISO8601DateFormatter().string(from: Date())])
        }
        let totals = try counts(queue)
        stats.files = totals.files
        stats.symbols = totals.symbols
        stats.references = totals.references
        stats.resolved = totals.resolved
        stats.ambiguous = totals.ambiguous
        stats.external = totals.external
        stats.imports = totals.imports
        stats.resolvedImports = totals.resolvedImports
        stats.symbolEdges = totals.symbolEdges
        stats.fileEdges = totals.fileEdges
        stats.languages = totals.languages
        // Readers that open the graph with `immutable=1` ignore the -wal file.
        try queue.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
        stats.durationMs = Int(Date().timeIntervalSince(started) * 1_000)
        return stats
    }

    /// Returns the names of the symbols it removed and added.
    static func write(path: String, hash: String, grammar: CodeGrammar, parsed: ParsedCode?, existingID: Int64?,
                      db: Database) throws -> Set<String> {
        var names: Set<String> = []
        let fileID: Int64
        let module = CodeGraphResolver.module(of: path, grammar: grammar)
        if let existingID {
            names.formUnion(try String.fetchAll(db, sql: "SELECT DISTINCT name FROM symbols WHERE file_id = ?",
                                                arguments: [existingID]))
            try db.execute(sql: "DELETE FROM refs WHERE file_id = ?", arguments: [existingID])
            try db.execute(sql: "DELETE FROM symbols WHERE file_id = ?", arguments: [existingID])
            try db.execute(sql: "UPDATE files SET hash = ?, language = ?, module = ?, has_errors = ? WHERE id = ?",
                           arguments: [hash, grammar.rawValue, module, parsed?.hasErrors ?? true, existingID])
            fileID = existingID
        } else {
            try db.execute(sql: "INSERT INTO files(path, hash, language, module, has_errors) VALUES (?, ?, ?, ?, ?)",
                           arguments: [path, hash, grammar.rawValue, module, parsed?.hasErrors ?? true])
            fileID = db.lastInsertedRowID
        }
        guard let parsed else { return names }
        let insertSymbol = try db.makeStatement(sql: """
            INSERT INTO symbols(file_id, name, kind, container, line, end_line) VALUES (?, ?, ?, ?, ?, ?)
            """)
        var ids: [Int64] = []
        ids.reserveCapacity(parsed.definitions.count)
        for definition in parsed.definitions {
            try insertSymbol.execute(arguments: [fileID, definition.name, definition.kind, definition.container,
                                                 definition.line, definition.endLine])
            ids.append(db.lastInsertedRowID)
            names.insert(definition.name)
        }
        let insertRef = try db.makeStatement(sql: """
            INSERT INTO refs(file_id, source_id, name, kind, line, qualifier, dirty) VALUES (?, ?, ?, ?, ?, ?, 1)
            """)
        for reference in parsed.references {
            try insertRef.execute(arguments: [fileID, reference.source.map { ids[$0] }, reference.name,
                                              reference.kind, reference.line, reference.qualifier])
        }
        return names
    }

    // MARK: - Reading

    public static func stats(database: URL) throws -> CodeGraphStats {
        var stats = CodeGraphStats()
        let totals = try counts(try open(database))
        stats.files = totals.files
        stats.symbols = totals.symbols
        stats.references = totals.references
        stats.resolved = totals.resolved
        stats.ambiguous = totals.ambiguous
        stats.external = totals.external
        stats.imports = totals.imports
        stats.resolvedImports = totals.resolvedImports
        stats.symbolEdges = totals.symbolEdges
        stats.fileEdges = totals.fileEdges
        stats.languages = totals.languages
        return stats
    }

    struct Totals {
        var files = 0, symbols = 0, references = 0, resolved = 0, ambiguous = 0, external = 0
        var imports = 0, resolvedImports = 0, symbolEdges = 0, fileEdges = 0
        var languages: [String: Int] = [:]
    }

    static func counts(_ queue: DatabaseQueue) throws -> Totals {
        try queue.read { db in
            var totals = Totals()
            totals.files = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM files") ?? 0
            totals.symbols = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM symbols") ?? 0
            for row in try Row.fetchAll(db, sql: """
                SELECT kind = 'import' AS import, status, COUNT(*) AS n FROM refs GROUP BY 1, 2
                """) {
                let isImport: Bool = row["import"]
                let status: Int = row["status"]
                let n: Int = row["n"]
                if isImport {
                    totals.imports += n
                    if status == 1 { totals.resolvedImports += n }
                } else {
                    totals.references += n
                    switch status {
                    case 1: totals.resolved += n
                    case 2: totals.ambiguous += n
                    default: totals.external += n
                    }
                }
            }
            totals.symbolEdges = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM symbol_edges") ?? 0
            totals.fileEdges = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file_edges") ?? 0
            for row in try Row.fetchAll(db, sql: "SELECT language, COUNT(*) AS n FROM files GROUP BY language") {
                totals.languages[row["language"]] = row["n"]
            }
            return totals
        }
    }

    public static func sampleEdges(database: URL, kind: String = "call", count: Int) throws -> [CodeGraphEdgeSample] {
        try open(database).read { db in
            try Row.fetchAll(db, sql: """
                SELECT r.kind, f.path AS source_path, r.line AS source_line, src.name AS source_symbol,
                       s.name AS target_name, s.kind AS target_kind, s.container AS target_container,
                       tf.path AS target_path, s.line AS target_line
                FROM refs r
                JOIN files f ON f.id = r.file_id
                JOIN symbols s ON s.id = r.target_id
                JOIN files tf ON tf.id = s.file_id
                LEFT JOIN symbols src ON src.id = r.source_id
                WHERE r.status = 1 AND r.kind = ?
                ORDER BY random() LIMIT ?
                """, arguments: [kind, count]).map { row in
                CodeGraphEdgeSample(kind: row["kind"], sourcePath: row["source_path"], sourceLine: row["source_line"],
                                    sourceSymbol: row["source_symbol"], targetName: row["target_name"],
                                    targetKind: row["target_kind"], targetContainer: row["target_container"],
                                    targetPath: row["target_path"], targetLine: row["target_line"])
            }
        }
    }
}
