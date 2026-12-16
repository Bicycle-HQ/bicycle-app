import RuntimeCore
import Foundation

public enum FactStoreError: Error, Sendable, Equatable, LocalizedError {
    /// Corrupt JSON, or a `v` `FactStoreDocument` does not recognise.
    case unreadable(sessionID: String, detail: String)
    case writeFailed(sessionID: String, detail: String)
    case quarantineFailed(sessionID: String, detail: String)

    public var sessionID: String {
        switch self {
        case let .unreadable(id, _), let .writeFailed(id, _), let .quarantineFailed(id, _):
            return id
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .unreadable(sessionID, detail):
            return "Could not read the fact store for session \(sessionID): \(detail)"
        case let .writeFailed(sessionID, detail):
            return "Could not save the fact store for session \(sessionID): \(detail)"
        case let .quarantineFailed(sessionID, detail):
            return "Could not quarantine the corrupt fact store for session \(sessionID): \(detail)"
        }
    }
}

/// Separate from `FactStoreError` (keyed by session) so existing switches are unaffected.
public enum WorkingMemoryStoreError: Error, Sendable, Equatable, LocalizedError {
    case unreadable(boardID: UUID, detail: String)
    case writeFailed(boardID: UUID, detail: String)
    /// Another writer saved between the caller's read and this save.
    case staleVersion(boardID: UUID, expected: Int, found: Int)

    public var errorDescription: String? {
        switch self {
        case let .unreadable(boardID, detail):
            return "Could not read the working memory for board \(boardID.uuidString): \(detail)"
        case let .writeFailed(boardID, detail):
            return "Could not save the working memory for board \(boardID.uuidString): \(detail)"
        case let .staleVersion(boardID, expected, found):
            return "The working memory for board \(boardID.uuidString) changed while it was being rewritten "
                + "(read version \(expected), found version \(found))"
        }
    }
}

/// One JSON file per session, also per-board memory. `withLockedDocument` holds one `flock` across
/// read, mutate and publish; separate `load`/`save` (tests and recovery only) would lose racing
/// updates.
public struct FactStore: WorkingMemoryStore {
    public let directory: URL

    /// Injectable per instance for tests. The live path is only ever written by an atomic rename, so readers never see a torn file.
    public var publish: @Sendable (URL, URL) throws -> Void = { staged, target in
        _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
    }

    public let boardsDirectory: URL

    public var sessionFacts: FactStore { self }

    public static var defaultDirectory: URL {
        SupportDirectories.supportDirectory
            .appendingPathComponent("facts", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    public static var defaultBoardsDirectory: URL {
        SupportDirectories.supportDirectory
            .appendingPathComponent("facts", isDirectory: true)
            .appendingPathComponent("boards", isDirectory: true)
    }

    /// With a non-default `directory`, board memories go to `<directory>/boards` so tests stay self-contained.
    public init(directory: URL = FactStore.defaultDirectory) {
        let boards = directory.standardizedFileURL == Self.defaultDirectory.standardizedFileURL
            ? Self.defaultBoardsDirectory
            : directory.appendingPathComponent("boards", isDirectory: true)
        self.init(directory: directory, boardsDirectory: boards)
    }

    public init(directory: URL, boardsDirectory: URL) {
        self.directory = directory
        self.boardsDirectory = boardsDirectory
    }

    // MARK: - Read

    /// An empty `.pending` document when no file exists; throws `.unreadable` for bad bytes rather
    /// than hiding corruption. Does not lock: writes are atomic renames.
    public func load(sessionID: String) throws -> FactStoreDocument {
        try decodeOrEmpty(sessionID: sessionID, repoPath: "")
    }

    private func decodeOrEmpty(sessionID: String, repoPath: String) throws -> FactStoreDocument {
        let data: Data
        do {
            data = try Data(contentsOf: url(for: sessionID))
        } catch let error as NSError where Self.isMissingFileError(error) {
            return FactStoreDocument(sessionID: sessionID, repoPath: repoPath)
        } catch {
            throw FactStoreError.unreadable(sessionID: sessionID, detail: error.localizedDescription)
        }

        do {
            return try Self.decoder.decode(FactStoreDocument.self, from: data)
        } catch {
            throw FactStoreError.unreadable(sessionID: sessionID, detail: error.localizedDescription)
        }
    }

    // MARK: - Write

    /// For tests and post-quarantine recovery; production read-modify-write goes through `withLockedDocument`.
    public func save(_ document: FactStoreDocument) throws {
        try writeLocked(document)
    }

    private func writeLocked(_ document: FactStoreDocument) throws {
        let data: Data
        do {
            data = try Self.encoder.encode(document)
        } catch {
            throw FactStoreError.writeFailed(sessionID: document.sessionID, detail: error.localizedDescription)
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw FactStoreError.writeFailed(sessionID: document.sessionID, detail: error.localizedDescription)
        }

        let staged = directory.appendingPathComponent(".factstore-\(UUID().uuidString).tmp")
        do {
            try DurableFile.writeDurably(data, to: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw FactStoreError.writeFailed(
                sessionID: document.sessionID,
                detail: "durable write failed: \(error)"
            )
        }

        do {
            try publish(staged, url(for: document.sessionID))
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw FactStoreError.writeFailed(sessionID: document.sessionID, detail: error.localizedDescription)
        }
    }

    // MARK: - The one transactional API

    /// Holds the session lock across load, `mutate` and publish. `repoPath` seeds a new document
    /// only. If `mutate` throws, nothing is written.
    @discardableResult
    public func withLockedDocument<T>(
        sessionID: String,
        repoPath: String,
        _ mutate: (inout FactStoreDocument) throws -> T
    ) throws -> T {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw FactStoreError.writeFailed(sessionID: sessionID, detail: error.localizedDescription)
        }

        let lockURL = directory.appendingPathComponent("\(Self.percentEncode(sessionID)).lock")
        do {
            return try DurableFile.withLock(at: lockURL) {
                var document = try decodeOrEmpty(sessionID: sessionID, repoPath: repoPath)
                let result = try mutate(&document)
                try writeLocked(document)
                return result
            }
        } catch let error as DurableFile.LockError {
            // Never proceed unlocked: a lost summary is not recoverable.
            throw FactStoreError.writeFailed(
                sessionID: sessionID,
                detail: "could not lock the fact store (\(error))"
            )
        }
    }

    // MARK: - Quarantine

    /// A subdirectory: a sibling `.json` would be picked up by scans for live files.
    public var quarantineDirectory: URL {
        directory.appendingPathComponent("quarantine", isDirectory: true)
    }

    /// Lets the next `withLockedDocument` start fresh instead of throwing `.unreadable` forever. Locked like every mutation.
    @discardableResult
    public func quarantine(sessionID: String) throws -> URL {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw FactStoreError.quarantineFailed(sessionID: sessionID, detail: error.localizedDescription)
        }

        let lockURL = directory.appendingPathComponent("\(Self.percentEncode(sessionID)).lock")
        do {
            return try DurableFile.withLock(at: lockURL) {
                let source = url(for: sessionID)
                let destination = quarantineDirectory.appendingPathComponent(
                    "\(Self.percentEncode(sessionID)).corrupt-\(Self.quarantineStamp()).json"
                )
                do {
                    try FileManager.default.createDirectory(
                        at: quarantineDirectory, withIntermediateDirectories: true
                    )
                    try FileManager.default.moveItem(at: source, to: destination)
                } catch {
                    throw FactStoreError.quarantineFailed(
                        sessionID: sessionID, detail: error.localizedDescription
                    )
                }
                return destination
            }
        } catch let error as FactStoreError {
            throw error
        } catch let error as DurableFile.LockError {
            throw FactStoreError.quarantineFailed(
                sessionID: sessionID, detail: "could not lock the fact store (\(error))"
            )
        }
    }

    // MARK: - Board working memory

    public func memoryURL(for boardID: UUID) -> URL {
        boardsDirectory.appendingPathComponent("\(boardID.uuidString).json")
    }

    private func memoryLockURL(for boardID: UUID) -> URL {
        boardsDirectory.appendingPathComponent("\(boardID.uuidString).lock")
    }

    public static let carryOverSource = "fact store carry-over"

    public static let carryOverSummaryLimit = 20

    static func carryOver(from old: FactStoreDocument, boardID: UUID) -> WorkingMemory {
        var disk = ""
        if old.metadataOrigin != .pending {
            disk = FactStoreRenderer.metadata(old)
            let header = "# PROJECT\n"
            if disk.hasPrefix(header) { disk.removeFirst(header.count) }
            while disk.hasSuffix("\n") { disk.removeLast() }
        }

        let formatter = ISO8601DateFormatter()
        let cache = old.summaries
            .prefix(carryOverSummaryLimit)
            .reversed()
            .map { summary in
                WorkingMemory.CacheEntry(
                    id: summary.turnID,
                    text: summary.text,
                    source: carryOverSource,
                    writtenAt: formatter.date(from: summary.at) ?? Date(timeIntervalSince1970: 0)
                )
            }

        return WorkingMemory(
            boardID: boardID,
            repoPath: old.repoPath.isEmpty ? nil : old.repoPath,
            version: 1,
            disk: disk,
            cache: Array(cache),
            updatedAt: Date(),
            producedByJob: nil,
            transcriptOffsets: [:]
        )
    }

    /// One `flock` across read, `mutate` and publish. Does not check `version`. Leaving nil writes
    /// nothing; a throw writes nothing.
    @discardableResult
    public func withLockedMemory<T>(
        boardID: UUID,
        _ mutate: (inout WorkingMemory?) throws -> T
    ) throws -> T {
        do {
            try FileManager.default.createDirectory(at: boardsDirectory, withIntermediateDirectories: true)
        } catch {
            throw WorkingMemoryStoreError.writeFailed(boardID: boardID, detail: error.localizedDescription)
        }

        do {
            return try DurableFile.withLock(at: memoryLockURL(for: boardID)) {
                var memory = try decodeMemory(boardID: boardID)
                let result = try mutate(&memory)
                if let memory {
                    try writeMemory(memory, boardID: boardID)
                }
                return result
            }
        } catch let error as DurableFile.LockError {
            throw WorkingMemoryStoreError.writeFailed(
                boardID: boardID,
                detail: "could not lock the working memory (\(error))"
            )
        }
    }

    /// Writes only when the on-disk version (0 with no file) matches `expectedVersion`.
    public func writeMemoryRecord(_ memory: WorkingMemory, expectedVersion: Int) throws {
        try withLockedMemory(boardID: memory.boardID) { current in
            let found = current?.version ?? 0
            guard found == expectedVersion else {
                throw WorkingMemoryStoreError.staleVersion(
                    boardID: memory.boardID, expected: expectedVersion, found: found
                )
            }
            current = memory
        }
    }

    /// Removed under the lock; the lock file goes after release. Does not create `boardsDirectory` just to lock.
    public func deleteMemoryRecord(boardID: UUID) throws {
        guard FileManager.default.fileExists(atPath: boardsDirectory.path) else { return }

        let lockURL = memoryLockURL(for: boardID)
        do {
            try DurableFile.withLock(at: lockURL) {
                do {
                    try FileManager.default.removeItem(at: memoryURL(for: boardID))
                } catch let error as NSError where Self.isMissingFileError(error) {
                    return
                } catch {
                    throw WorkingMemoryStoreError.writeFailed(boardID: boardID, detail: error.localizedDescription)
                }
            }
        } catch let error as DurableFile.LockError {
            throw WorkingMemoryStoreError.writeFailed(
                boardID: boardID,
                detail: "could not lock the working memory (\(error))"
            )
        }
        try? FileManager.default.removeItem(at: lockURL)
    }

    /// Does not lock: writes are atomic renames.
    public func readMemoryRecord(boardID: UUID) throws -> WorkingMemory? {
        try decodeMemory(boardID: boardID)
    }

    private func decodeMemory(boardID: UUID) throws -> WorkingMemory? {
        let data: Data
        do {
            data = try Data(contentsOf: memoryURL(for: boardID))
        } catch let error as NSError where Self.isMissingFileError(error) {
            return nil
        } catch {
            throw WorkingMemoryStoreError.unreadable(boardID: boardID, detail: error.localizedDescription)
        }

        do {
            return try Self.decoder.decode(WorkingMemory.self, from: data)
        } catch {
            throw WorkingMemoryStoreError.unreadable(boardID: boardID, detail: error.localizedDescription)
        }
    }

    private func writeMemory(_ memory: WorkingMemory, boardID: UUID) throws {
        let data: Data
        do {
            data = try Self.encoder.encode(memory)
        } catch {
            throw WorkingMemoryStoreError.writeFailed(boardID: boardID, detail: error.localizedDescription)
        }

        let staged = boardsDirectory.appendingPathComponent(".workingmemory-\(UUID().uuidString).tmp")
        do {
            try DurableFile.writeDurably(data, to: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw WorkingMemoryStoreError.writeFailed(boardID: boardID, detail: "durable write failed: \(error)")
        }

        do {
            try publish(staged, memoryURL(for: boardID))
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw WorkingMemoryStoreError.writeFailed(boardID: boardID, detail: error.localizedDescription)
        }
    }

    // MARK: - Filenames

    /// Percent-encodes everything outside RFC 3986 unreserved, `%` included, so distinct ids never collide.
    public func url(for sessionID: String) -> URL {
        directory.appendingPathComponent("\(Self.percentEncode(sessionID)).json")
    }

    private static let unreserved: Set<UInt8> = {
        var set = Set<UInt8>()
        for byte in UInt8(ascii: "A")...UInt8(ascii: "Z") { set.insert(byte) }
        for byte in UInt8(ascii: "a")...UInt8(ascii: "z") { set.insert(byte) }
        for byte in UInt8(ascii: "0")...UInt8(ascii: "9") { set.insert(byte) }
        set.insert(UInt8(ascii: "-"))
        set.insert(UInt8(ascii: "."))
        set.insert(UInt8(ascii: "_"))
        set.insert(UInt8(ascii: "~"))
        return set
    }()

    private static func percentEncode(_ sessionID: String) -> String {
        var result = ""
        result.reserveCapacity(sessionID.utf8.count)
        for byte in sessionID.utf8 {
            if unreserved.contains(byte) {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    private static func quarantineStamp() -> String {
        String(Int(Date().timeIntervalSince1970 * 1_000_000))
    }

    private static func isMissingFileError(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain
            && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError)
    }

    // MARK: - Coding

    /// `.sortedKeys` keeps a no-op round trip byte-identical.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}
