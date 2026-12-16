import CryptoKit
import Foundation
import KnowledgeBase

/// A file's hash with the size and modified time it was taken at.
public struct FileStamp: Codable, Sendable, Equatable {
    public var size: Int
    public var modified: Double
    public var hash: String
}

/// `kb-state.json` in the base owner's folder; replaces `repo-map.json`, which is not written.
public struct KnowledgeBaseState: Codable, Sendable, Equatable {
    public static let fileName = "kb-state.json"
    public static let currentScheme = 3

    public var scheme = KnowledgeBaseState.currentScheme
    /// Nil for a folder that is not git, or until a run completes.
    public var head: String?
    /// Path → SHA-256.
    public var files: [String: String] = [:]
    /// The listed files' total size: the measure a change is weighed against.
    public var totalBytes: Int?
    /// The last scan's stamps, so the next scan reads only files that moved.
    public var stamps: [String: FileStamp]?
    /// For a folder that is not git: one digest over the listed files' path, size and modification time.
    public var folderDigest: String?
    public var mode: String?
    public var harness: String?
    public var model: String?
    public var effort: String?
    public var promptVersion: String?
    /// True from a run's start until its answer is saved.
    public var pending = false
    /// Nil when the last run saved.
    public var failed: String?
    public var outcome: String?
    /// Document key ("overview", "subsystems/<slug>", "flows/<slug>") → the paths its citations name.
    public var citations: [String: [String]] = [:]
    public var startedAt: Date?
    public var finishedAt: Date?
    public var lastFullAt: Date?
    public var patchesSinceFull = 0
    public var minutes: Double?
    public var turns: Int?
    public var toolCalls: Int?
    public var costUSD: Double?

    public init() {}

    public static func url(ownerDirectory: URL) -> URL {
        ownerDirectory.appendingPathComponent(fileName)
    }

    public static func load(ownerDirectory: URL) -> KnowledgeBaseState? {
        guard let data = try? Data(contentsOf: url(ownerDirectory: ownerDirectory)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(KnowledgeBaseState.self, from: data)
    }

    public func save(ownerDirectory: URL) throws {
        let target = Self.url(ownerDirectory: ownerDirectory)
        try FileManager.default.createDirectory(at: ownerDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: target, options: .atomic)
    }

    // MARK: - Scan

    /// Reads only files whose size or modified time moved since `old`. Unreadable files are left out.
    public static func stamps(_ paths: [String], root: URL, reusing old: [String: FileStamp]) -> [String: FileStamp] {
        var out: [String: FileStamp] = [:]
        for path in paths {
            let url = root.appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let modified = values.contentModificationDate?.timeIntervalSince1970 else { continue }
            if let kept = old[path], kept.size == size, kept.modified == modified {
                out[path] = kept
                continue
            }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            out[path] = FileStamp(size: size, modified: modified,
                                  hash: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        return out
    }

    public static func listedPaths(repoPath: String) -> (code: [String], documents: [String]) {
        let code = ProjectCode.paths(repoPath: repoPath)
        let codeSet = Set(code)
        let documents = ProjectDocuments.paths(repoPath: repoPath).filter {
            !codeSet.contains($0)
                && KnowledgeBaseDocumentListing.extensions.contains(($0 as NSString).pathExtension.lowercased())
        }
        return (code, documents)
    }

    /// Blocking: lists and stats every file.
    public static func folderDigest(repoPath: String) -> String {
        let root = URL(fileURLWithPath: repoPath).standardizedFileURL
        let listed = listedPaths(repoPath: repoPath)
        var text = ""
        for path in (listed.code + listed.documents).sorted() {
            let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? -1
            let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            text += "\(path)\t\(size)\t\(modified)\n"
        }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// At most one knowledge base agent run at a time across the app.
public final class KnowledgeBaseRunGate: @unchecked Sendable {
    public static let shared = KnowledgeBaseRunGate()

    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public var isBusy: Bool { lock.lock(); defer { lock.unlock() }; return busy }

    /// Pair every `acquire` with one `release`.
    public func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if busy {
                waiters.append(continuation)
                lock.unlock()
            } else {
                busy = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    public func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}
