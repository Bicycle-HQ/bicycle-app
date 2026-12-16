import Base
import Foundation

/// Nothing is replayed at launch; read it with `scripts/state-timeline.py`.
public final class StateJournal: @unchecked Sendable {
    public let directory: URL
    private var handles: [String: FileHandle] = [:]
    private let encoder: JSONEncoder
    private let day: DateFormatter

    public init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".canvas-mac/state", isDirectory: true)) {
        self.directory = directory
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(identifier: "UTC")
        day.dateFormat = "yyyy-MM-dd"
    }

    deinit { for handle in handles.values { try? handle.close() } }

    public func file(for scope: StateKey.Scope, date: Date = Date()) -> URL {
        directory.appendingPathComponent("\(Self.slug(scope))-\(day.string(from: date)).jsonl")
    }

    func append(_ change: StateChange, loggedMono: UInt64) {
        struct Line: Encodable {
            let change: StateChange
            let loggedMono: UInt64
            let board: String?
            func encode(to encoder: any Encoder) throws {
                try change.encode(to: encoder)
                var c = encoder.container(keyedBy: Extra.self)
                try c.encode(loggedMono, forKey: .loggedMono)
                try c.encode(change.key.description, forKey: .keyText)
                if let board { try c.encode(board, forKey: .board) }
            }
            enum Extra: String, CodingKey { case loggedMono, keyText, board }
        }
        let url = file(for: change.key.scope, date: change.commitWall)
        guard let data = try? encoder.encode(Line(change: change, loggedMono: loggedMono,
                                                  board: change.key.scope.board?.uuidString.lowercased()))
        else { return }
        guard let handle = handle(for: url) else { return }
        handle.write(data + Data("\n".utf8))
    }

    private func handle(for url: URL) -> FileHandle? {
        if let open = handles[url.path] { return open }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        handles[url.path] = handle
        return handle
    }

    static func slug(_ scope: StateKey.Scope) -> String {
        switch scope {
        case let .board(id): String(id.uuidString.lowercased().prefix(8))
        case let .device(name): "device-" + name.replacingOccurrences(of: "/", with: "_")
        case .app: "app"
        }
    }
}

public enum StateDump {
    @discardableResult
    public static func write(store: InMemoryStateStore, scope: StateKey.Scope, reason: String,
                             directory: URL = FileManager.default.homeDirectoryForCurrentUser
                                 .appendingPathComponent(".canvas-mac/state/dumps", isDirectory: true)) -> URL? {
        let snapshot = store.snapshot(scope)
        let changes = store.changes(scope, after: 0)
        let keys: [[String: String]] = snapshot.records.sorted { $0.key < $1.key }.map { key, record in
            var row = record.value.fields
            row["key"] = key.description
            row["version"] = String(record.version)
            row["seq"] = String(record.seq)
            row["cause"] = record.cause.description
            if let at = record.expireAt { row["expireAt"] = ISO8601DateFormatter().string(from: at) }
            if record.expired { row["expired"] = "true" }
            return row
        }
        struct Dump: Encodable {
            let scope: String
            let reason: String
            let seq: UInt64
            let takenAt: Date
            let keys: [[String: String]]
            let changes: [StateChange]
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(Dump(scope: scope.description, reason: reason, seq: snapshot.seq,
                                                  takenAt: snapshot.takenAt, keys: keys, changes: changes))
        else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = Int(snapshot.takenAt.timeIntervalSince1970 * 1000)
        let url = directory.appendingPathComponent("\(StateJournal.slug(scope))-\(stamp).json")
        do {
            try data.write(to: url)
            Trace.line("state dump written scope=\(scope) keys=\(keys.count) changes=\(changes.count)"
                       + " reason=\(reason) path=\(url.path)", channel: .state)
            return url
        } catch {
            Trace.line("state dump failed scope=\(scope) reason=\(reason): \(error)", channel: .state)
            return nil
        }
    }
}
