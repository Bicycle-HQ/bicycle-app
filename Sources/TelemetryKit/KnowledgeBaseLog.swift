import Foundation
import Runtime
import Synchronization

public struct KnowledgeBaseProducer: Codable, Sendable, Equatable {
    public var harness: String
    public var model: String?
    public var effort: String?
    /// `cli`. Older lines may name an API route.
    public var route: String
    public var promptVersion: String

    public init(harness: String, model: String?, effort: String?, route: String, promptVersion: String) {
        self.harness = harness
        self.model = model
        self.effort = effort
        self.route = route
        self.promptVersion = promptVersion
    }
}

public struct KnowledgeBaseModel: Codable, Sendable, Equatable {
    public var harness: String
    public var model: String?
    public var effort: String?
    public var route: String?

    public init(harness: String, model: String?, effort: String?, route: String?) {
        self.harness = harness
        self.model = model
        self.effort = effort
        self.route = route
    }
}

public struct KnowledgeBaseTotals: Codable, Sendable, Equatable {
    public var written: Int
    public var removed: Int
    public var failed: Int
    public var durationMs: Int
    public var stopped: String?

    public init(written: Int = 0, removed: Int = 0, failed: Int = 0, durationMs: Int = 0, stopped: String? = nil) {
        self.written = written
        self.removed = removed
        self.failed = failed
        self.durationMs = durationMs
        self.stopped = stopped
    }

    private enum CodingKeys: String, CodingKey { case written, removed, failed, durationMs, stopped }

    /// Module-map lines carry other fields and no `removed`; they still decode.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        written = try container.decodeIfPresent(Int.self, forKey: .written) ?? 0
        removed = try container.decodeIfPresent(Int.self, forKey: .removed) ?? 0
        failed = try container.decodeIfPresent(Int.self, forKey: .failed) ?? 0
        durationMs = try container.decodeIfPresent(Int.self, forKey: .durationMs) ?? 0
        stopped = try container.decodeIfPresent(String.self, forKey: .stopped)
    }
}

public struct KnowledgeBaseAgentRun: Codable, Sendable, Equatable {
    public var scope: String
    public var mode: String
    public var harness: String
    public var outcome: String
    public var turns: Int
    public var durationMs: Int
    public var tokens: [String: Int]
    public var costUSD: Double?
    public var subsystems: Int
    public var flows: Int
    public var bytes: Int
    public var repaired: Bool

    public init(scope: String, mode: String, harness: String, outcome: String, turns: Int, durationMs: Int,
                tokens: [String: Int], costUSD: Double?, subsystems: Int, flows: Int, bytes: Int, repaired: Bool) {
        self.scope = scope
        self.mode = mode
        self.harness = harness
        self.outcome = outcome
        self.turns = turns
        self.durationMs = durationMs
        self.tokens = tokens
        self.costUSD = costUSD
        self.subsystems = subsystems
        self.flows = flows
        self.bytes = bytes
        self.repaired = repaired
    }
}

public struct KnowledgeBaseGraphStats: Codable, Sendable, Equatable {
    public var files: Int
    public var parsed: Int
    public var removed: Int
    public var symbols: Int
    public var references: Int
    public var resolved: Int
    public var ambiguous: Int
    public var external: Int
    public var symbolEdges: Int
    public var fileEdges: Int
    public var languages: [String: Int]

    public init(files: Int, parsed: Int, removed: Int, symbols: Int, references: Int, resolved: Int,
                ambiguous: Int, external: Int, symbolEdges: Int, fileEdges: Int, languages: [String: Int]) {
        self.files = files
        self.parsed = parsed
        self.removed = removed
        self.symbols = symbols
        self.references = references
        self.resolved = resolved
        self.ambiguous = ambiguous
        self.external = external
        self.symbolEdges = symbolEdges
        self.fileEdges = fileEdges
        self.languages = languages
    }
}

public enum KnowledgeBaseEvent: Sendable, Equatable {
    case runStart(trigger: String, scope: String, mode: String, producer: KnowledgeBaseProducer)
    /// Records from before the base snapshot may say `no.cleanWorktree`.
    case refreshDeferred(reason: String)
    case agentRunEnd(KnowledgeBaseAgentRun)
    case runEnd(totals: KnowledgeBaseTotals)
    case graphBuilt(stats: KnowledgeBaseGraphStats, durationMs: Int)
    case graphFailed(reason: String, durationMs: Int)
    case modelChanged(old: KnowledgeBaseModel?, new: KnowledgeBaseModel?, changedBy: String)

    public var name: String {
        switch self {
        case .runStart: "run.start"
        case .refreshDeferred: "refresh.deferred"
        case .agentRunEnd: "agent.run.end"
        case .runEnd: "run.end"
        case .graphBuilt: "graph.built"
        case .graphFailed: "graph.failed"
        case .modelChanged: "model.changed"
        }
    }
}

public struct KnowledgeBaseRecord: Codable, Sendable, Equatable {
    public var ts: Date
    public var event: String
    public var repoID: String
    public var worktreeID: String?
    public var boardID: String
    public var runID: String
    public var trigger: String?
    public var scope: String?
    public var mode: String?
    public var reason: String?
    public var producer: KnowledgeBaseProducer?
    public var totals: KnowledgeBaseTotals?
    public var agentRun: KnowledgeBaseAgentRun?
    public var oldProducer: KnowledgeBaseModel?
    public var newProducer: KnowledgeBaseModel?
    public var changedBy: String?
    public var graph: KnowledgeBaseGraphStats?
    public var durationMs: Int?
}

/// Knowledge base indexing log; written whatever the Debug setting is, and never deleted.
public final class KnowledgeBaseLog: Sendable {

    public struct Run: Sendable {
        public let log: KnowledgeBaseLog
        public let repoID: String
        public let worktreeID: String?
        public let boardID: UUID
        public let runID: UUID

        public func write(_ event: KnowledgeBaseEvent) {
            log.write(event, repoID: repoID, worktreeID: worktreeID, boardID: boardID, runID: runID)
        }
    }

    public static let defaultMaxFileBytes = 5 * 1024 * 1024

    public let directory: URL
    private let maxFileBytes: Int
    private let now: @Sendable () -> Date
    private let lock = Mutex(())

    public init(root: URL = SupportDirectories.supportDirectory, maxFileBytes: Int = defaultMaxFileBytes,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = root.appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("knowledge-base", isDirectory: true)
        self.maxFileBytes = maxFileBytes
        self.now = now
    }

    public func run(repoID: String, worktreeID: String? = nil, boardID: UUID, runID: UUID = UUID()) -> Run {
        Run(log: self, repoID: repoID, worktreeID: worktreeID, boardID: boardID, runID: runID)
    }

    public func write(_ event: KnowledgeBaseEvent, repoID: String, worktreeID: String?, boardID: UUID, runID: UUID) {
        var record = KnowledgeBaseRecord(ts: now(), event: event.name, repoID: repoID, worktreeID: worktreeID,
                                         boardID: boardID.uuidString, runID: runID.uuidString)
        switch event {
        case let .runStart(trigger, scope, mode, producer):
            record.producer = producer
            record.trigger = trigger
            record.scope = scope
            record.mode = mode
        case let .refreshDeferred(reason):
            record.reason = reason
        case let .agentRunEnd(run):
            record.agentRun = run
            record.scope = run.scope
            record.mode = run.mode
            record.durationMs = run.durationMs
        case let .runEnd(totals):
            record.totals = totals
        case let .graphBuilt(stats, durationMs):
            record.graph = stats
            record.durationMs = durationMs
        case let .graphFailed(reason, durationMs):
            record.reason = reason
            record.durationMs = durationMs
        case let .modelChanged(old, new, changedBy):
            record.oldProducer = old
            record.newProducer = new
            record.changedBy = changedBy
        }
        guard var line = try? Self.encoder.encode(record) else { return }
        line.append(0x0A)
        lock.withLock { _ in append(line, repoID: repoID, at: record.ts) }
    }

    public func latestRun(repoID: String) -> KnowledgeBaseRecord? {
        let prefix = Self.fileName(repoID) + "-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var latest: KnowledgeBaseRecord?
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".jsonl") {
            guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent(name).path)
            else { continue }
            for line in data.split(separator: 0x0A) {
                guard let record = try? Self.decoder.decode(KnowledgeBaseRecord.self, from: Data(line)),
                      record.repoID == repoID,
                      record.event == "run.end" || record.event == "refresh.deferred" else { continue }
                if latest.map({ record.ts >= $0.ts }) ?? true { latest = record }
            }
        }
        return latest
    }

    public func record(repoID: String, runID: String, event: String) -> KnowledgeBaseRecord? {
        let prefix = Self.fileName(repoID) + "-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var found: KnowledgeBaseRecord?
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".jsonl") {
            guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent(name).path)
            else { continue }
            for line in data.split(separator: 0x0A) {
                guard let record = try? Self.decoder.decode(KnowledgeBaseRecord.self, from: Data(line)),
                      record.repoID == repoID, record.runID == runID, record.event == event else { continue }
                if found.map({ record.ts >= $0.ts }) ?? true { found = record }
            }
        }
        return found
    }

    private func append(_ line: Data, repoID: String, at date: Date) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let stem = Self.fileName(repoID) + "-" + Self.day(date)
        var index = 0
        while fm.fileExists(atPath: file(stem, index + 1).path) { index += 1 }
        var url = file(stem, index)
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > 0, size + line.count > maxFileBytes { url = file(stem, index + 1) }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }

    private func file(_ stem: String, _ index: Int) -> URL {
        directory.appendingPathComponent(index == 0 ? "\(stem).jsonl" : "\(stem).\(index).jsonl")
    }

    static func fileName(_ repoID: String) -> String {
        String(repoID.unicodeScalars.map { scalar -> Character in
            let c = Character(scalar)
            return (c.isASCII && (c.isLetter || c.isNumber)) || c == "." || c == "_" || c == "-" ? c : "_"
        })
    }

    static func day(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(timestampFormatter().string(from: date))
        }
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = timestampFormatter().date(from: text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: text))
            }
            return date
        }
        return decoder
    }

    private static func timestampFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}
