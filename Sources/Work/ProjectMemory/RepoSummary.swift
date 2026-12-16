import Base
import Runtime
import KnowledgeBase
import Foundation

/// The project part of every board's L1, written by the base's reduce; overlay runs do not write it.
public enum RepoSummary {
    public static let fileName = "summary.json"

    private struct Stored: Codable {
        var version: Int
        var markdown: String
        var updatedAt: Date
    }

    private static let lock = NSLock()

    static func url(ownerDirectory: URL) -> URL { ownerDirectory.appendingPathComponent(fileName) }

    /// Nil when the reduce has not written one.
    public static func read(ownerDirectory: URL) -> (text: String, version: Int)? {
        lock.lock(); defer { lock.unlock() }
        return load(url(ownerDirectory: ownerDirectory)).map { ($0.markdown, $0.version) }
    }

    public static func read(repoID: String, in repos: URL = SupportDirectories.reposDirectory)
        -> (text: String, version: Int)? {
        read(ownerDirectory: RepoKnowledgeBase.baseDirectory(repoID: repoID, in: repos))
    }

    /// Saves only while the stored summary is still the one read (its version, or its text).
    public static func save(ownerDirectory: URL, markdown: String, expectedVersion: Int,
                            expectedText: String, now: Date = Date()) -> BoardMemoryWriter.CheckedSave {
        lock.lock(); defer { lock.unlock() }
        let target = url(ownerDirectory: ownerDirectory)
        let current = load(target)
        guard (current?.version ?? 0) == expectedVersion || (current?.markdown ?? "") == expectedText else {
            return .changed
        }
        do {
            try FileManager.default.createDirectory(at: ownerDirectory, withIntermediateDirectories: true)
            let stored = Stored(version: (current?.version ?? 0) + 1, markdown: markdown, updatedAt: now)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(stored).write(to: target, options: .atomic)
            return .written
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    public static func save(repoID: String, in repos: URL = SupportDirectories.reposDirectory, markdown: String,
                            expectedVersion: Int, expectedText: String) -> BoardMemoryWriter.CheckedSave {
        save(ownerDirectory: RepoKnowledgeBase.baseDirectory(repoID: repoID, in: repos), markdown: markdown,
             expectedVersion: expectedVersion, expectedText: expectedText)
    }

    static func remove(ownerDirectory: URL) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url(ownerDirectory: ownerDirectory))
    }

    private static func load(_ url: URL) -> Stored? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Stored.self, from: data)
    }

    /// A board with no repository summary yet keeps its own.
    public static func l1(_ memory: WorkingMemory?, boardID: UUID, folder: String?, repoID: String?,
                          in repos: URL) -> WorkingMemory? {
        guard let folder, let repoID, let summary = read(repoID: repoID, in: repos),
              !summary.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return memory }
        var rendered = memory ?? WorkingMemory(boardID: boardID, repoPath: folder, version: 0, disk: "", cache: [],
                                               updatedAt: Date(), producedByJob: nil, transcriptOffsets: [:])
        guard rendered.disk != summary.text else { return rendered }
        rendered.disk = summary.text
        rendered.rebuildTranscriptionKeywords()
        return rendered
    }
}

/// Writes go to `base` unchanged, so a checked save compares against the board's own record.
public final class RepoSummaryMemoryStore: WorkingMemoryStore, @unchecked Sendable {
    private let base: any WorkingMemoryStore
    private let repos: URL
    private let folder: @Sendable (UUID) -> String?
    private let lock = NSLock()
    private var repoIDs: [String: String] = [:]

    public init(base: any WorkingMemoryStore, repos: URL = SupportDirectories.reposDirectory,
                folder: @escaping @Sendable (UUID) -> String?) {
        self.base = base
        self.repos = repos
        self.folder = folder
    }

    public func readMemoryRecord(boardID: UUID) throws -> WorkingMemory? {
        let memory = try base.readMemoryRecord(boardID: boardID)
        guard let folder = folder(boardID), !folder.trimmingCharacters(in: .whitespaces).isEmpty else { return memory }
        return RepoSummary.l1(memory, boardID: boardID, folder: folder, repoID: repoID(folder), in: repos)
    }

    public func writeMemoryRecord(_ memory: WorkingMemory, expectedVersion: Int) throws {
        try base.writeMemoryRecord(memory, expectedVersion: expectedVersion)
    }

    public func deleteMemoryRecord(boardID: UUID) throws { try base.deleteMemoryRecord(boardID: boardID) }

    public var sessionFacts: FactStore { base.sessionFacts }

    /// Resolved once per folder: git runs only the first time.
    private func repoID(_ folder: String) -> String {
        let key = RepoIdentity.folderKey(folder)
        lock.lock()
        if let cached = repoIDs[key] { lock.unlock(); return cached }
        lock.unlock()
        let resolved = RepoIdentity.resolve(folder: folder).repoID
        lock.lock(); repoIDs[key] = resolved; lock.unlock()
        return resolved
    }
}
