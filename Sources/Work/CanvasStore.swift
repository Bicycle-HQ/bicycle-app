import Base
import Runtime
import KnowledgeBase
import Darwin
import Foundation

/// A protocol so coordinator tests can drive an in-memory stub store.
public protocol OutcomeStore: Sendable {
    /// Newest-first by `stoppedAt`. Does not repair `.extracting` cards.
    func load(sessionID: String) throws -> [OutcomeCard]

    /// Also rewrites `.extracting` cards to `.interrupted`. Call only at launch:
    /// from a live path it would race a running extraction.
    func loadRepairingInFlight(sessionID: String) throws -> [OutcomeCard]

    /// Returns full-fidelity cards; what lands on disk may be capped.
    @discardableResult
    func upsert(_ card: OutcomeCard) throws -> [OutcomeCard]

    /// One corrupt file is reported, not fatal to the other sessions.
    func loadAll() throws -> ([String: [OutcomeCard]], [StoreError])

    /// Lets the next `upsert` for that session start a fresh file.
    @discardableResult
    func quarantine(sessionID: String) throws -> URL

    /// Idempotent: a session with no cards returns `0`.
    @discardableResult
    func purge(sessionID: String) throws -> Int
}

public enum StoreError: Error, Sendable, Equatable, LocalizedError {
    case unreadable(sessionID: String, detail: String)
    /// `OutcomeCoordinator` turns this into a terminal `.failed(.notPersisted)` card.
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
            return "Could not read stored cards for session \(sessionID): \(detail)"
        case let .writeFailed(sessionID, detail):
            return "Could not save cards for session \(sessionID): \(detail)"
        case let .quarantineFailed(sessionID, detail):
            return "Could not quarantine the corrupt file for session \(sessionID): \(detail)"
        }
    }
}

/// One JSON file per session. An instance with an injected `directory` so its tests run in parallel.
/// Only `loadRepairingInFlight` repairs in-flight cards; repairing on `upsert` would rewrite a live extraction's card.
public struct CanvasStore: OutcomeStore {
    public let directory: URL

    /// Injectable so tests can fail the publish step. Rename is atomic, so readers never see a partial write.
    public var publish: @Sendable (URL, URL) throws -> Void = { staged, target in
        _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
    }

    /// Tie-break on `id` makes the order total; the tail decides which card gets the irreversible `factsAbandonedAt`.
    static func newerFirst(_ lhs: OutcomeCard, _ rhs: OutcomeCard) -> Bool {
        if lhs.stoppedAt != rhs.stoppedAt { return lhs.stoppedAt > rhs.stoppedAt }
        return lhs.id.uuidString > rhs.id.uuidString
    }

    public static let maxCards = 100

    /// Cards with an unconfirmed fact write kept past `maxCards`; older ones are marked `factsAbandonedAt`.
    public static let maxUnconfirmedRetained = 100

    public init(directory: URL = SupportDirectories.supportDirectory.appendingPathComponent(
        "canvases", isDirectory: true
    )) {
        self.directory = directory
    }

    // MARK: - OutcomeStore

    public func load(sessionID: String) throws -> [OutcomeCard] {
        let data: Data
        do {
            data = try Data(contentsOf: url(for: sessionID))
        } catch let error as NSError where Self.isMissingFileError(error) {
            return []
        } catch {
            throw StoreError.unreadable(sessionID: sessionID, detail: error.localizedDescription)
        }

        do {
            let cards = try Self.decoder.decode([OutcomeCard].self, from: data)
            return cards.sorted(by: Self.newerFirst)
        } catch {
            throw StoreError.unreadable(sessionID: sessionID, detail: error.localizedDescription)
        }
    }

    public func loadRepairingInFlight(sessionID: String) throws -> [OutcomeCard] {
        // Under the lock: a racing launch repair could revert a `.ready` card to `.interrupted`.
        try withSessionLock(sessionID) {
            try repairInFlightLocked(sessionID: sessionID)
        }
    }

    private func repairInFlightLocked(sessionID: String) throws -> [OutcomeCard] {
        let cards = try load(sessionID: sessionID)

        var didRepair = false
        let repaired = cards.map { card -> OutcomeCard in
            guard case .extracting = card.state else { return card }
            didRepair = true
            var rewritten = card
            rewritten.state = .interrupted("Bicycle quit before this finished")
            rewritten.resolvedAt = rewritten.resolvedAt ?? Date()
            return rewritten
        }

        guard didRepair else { return cards }
        return try save(repaired, sessionID: sessionID)
    }

    /// Exclusive `flock` on a separate `.lock` file; prevents lost updates between two Canvas processes.
    /// The data file is still stage-then-rename and never written through the locked fd, so a crash cannot empty it.
    private func withSessionLock<T>(_ sessionID: String, _ body: () throws -> T) throws -> T {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw StoreError.writeFailed(sessionID: sessionID, detail: error.localizedDescription)
        }

        let lockPath = directory.appendingPathComponent("\(Self.percentEncode(sessionID)).lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            // Never proceed unlocked: a failed write is recoverable, a lost card is not.
            throw StoreError.writeFailed(sessionID: sessionID,
                                         detail: "could not open the session lock (errno \(errno))")
        }
        defer { close(fd) }  // closing releases the lock, including on a throw

        guard flock(fd, LOCK_EX) == 0 else {
            throw StoreError.writeFailed(sessionID: sessionID,
                                         detail: "could not lock the session (errno \(errno))")
        }
        defer { _ = flock(fd, LOCK_UN) }

        return try body()
    }

    @discardableResult
    public func upsert(_ card: OutcomeCard) throws -> [OutcomeCard] {
        // The whole read-modify-write runs under the lock.
        try withSessionLock(card.sessionID) {
            var cards = try load(sessionID: card.sessionID)
            if let index = cards.firstIndex(where: { $0.id == card.id }) {
                cards[index] = card
            } else {
                cards.insert(card, at: 0)
            }
            return try save(cards, sessionID: card.sessionID)
        }
    }

    public func loadAll() throws -> ([String: [OutcomeCard]], [StoreError]) {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
        } catch let error as NSError where Self.isMissingFileError(error) {
            return ([:], [])
        }

        var sessions: [String: [OutcomeCard]] = [:]
        var errors: [StoreError] = []

        // Not recursive, so the quarantine subdirectory is skipped. Do not filter on `.corrupt-`: valid encoded ids can contain it.
        for fileURL in entries where fileURL.pathExtension == "json" {
            let sessionID = Self.sessionID(fromFilename: fileURL.deletingPathExtension().lastPathComponent)
            do {
                let data = try Data(contentsOf: fileURL)
                let cards = try Self.decoder.decode([OutcomeCard].self, from: data)
                sessions[sessionID] = cards.sorted(by: Self.newerFirst)
            } catch {
                errors.append(.unreadable(sessionID: sessionID, detail: error.localizedDescription))
            }
        }

        return (sessions, errors)
    }

    /// A subdirectory: a sibling `.json` file would be re-read by `loadAll` on every launch.
    public var quarantineDirectory: URL {
        directory.appendingPathComponent("quarantine", isDirectory: true)
    }

    @discardableResult
    public func quarantine(sessionID: String) throws -> URL {
        try withSessionLock(sessionID) {
            let source = url(for: sessionID)
            let destination = quarantineDirectory.appendingPathComponent(
                "\(Self.percentEncode(sessionID)).corrupt-\(Self.quarantineStamp()).json"
            )
            do {
                try FileManager.default.createDirectory(at: quarantineDirectory,
                                                        withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: source, to: destination)
            } catch {
                throw StoreError.quarantineFailed(sessionID: sessionID, detail: error.localizedDescription)
            }
            return destination
        }
    }

    /// Removes the lock file only after releasing the lock. A corrupt file still counts as removed, with `0` cards.
    @discardableResult
    public func purge(sessionID: String) throws -> Int {
        let count = try withSessionLock(sessionID) { () -> Int in
            let cards = (try? load(sessionID: sessionID))?.count ?? 0
            let target = url(for: sessionID)
            if FileManager.default.fileExists(atPath: target.path) {
                do {
                    try FileManager.default.removeItem(at: target)
                } catch {
                    throw StoreError.writeFailed(sessionID: sessionID, detail: error.localizedDescription)
                }
            }
            return cards
        }
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent("\(Self.percentEncode(sessionID)).lock"))
        return count
    }

    // MARK: - Filenames

    /// Percent-encodes every byte outside RFC 3986 unreserved, `%` included, so distinct ids never collide.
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

    /// Falls back to the raw stem if decoding fails.
    private static func sessionID(fromFilename stem: String) -> String {
        stem.removingPercentEncoding ?? stem
    }

    private static func quarantineStamp() -> String {
        String(Int(Date().timeIntervalSince1970 * 1_000_000))
    }

    private static func isMissingFileError(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain
            && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError)
    }

    // MARK: - Save

    /// Stage, fsync, atomic rename; the staged file is removed on failure.
    /// `.ready` cards with `factsRecordedAt == nil` survive the `maxCards` trim, up to `maxUnconfirmedRetained`, since replay reads them from disk.
    private func save(_ cards: [OutcomeCard], sessionID: String) throws -> [OutcomeCard] {
        let newestFirst = cards.sorted(by: Self.newerFirst)
        var trimmed = Array(newestFirst.prefix(Self.maxCards))
        let retainedIDs = Set(trimmed.map(\.id))
        let unconfirmedBeyondBound = newestFirst
            .dropFirst(Self.maxCards)
            .filter { card in
                guard case .ready = card.state else { return false }
                return card.factsRecordedAt == nil
                    && card.factsAbandonedAt == nil
                    && !retainedIDs.contains(card.id)
            }
        // Same order as `OutcomeCoordinator.replayPlan`, so the card abandoned is the one replay serves first.
        let byEnqueueOrder = unconfirmedBeyondBound.sorted { lhs, rhs in
            let lhsAt = lhs.resolvedAt ?? lhs.stoppedAt
            let rhsAt = rhs.resolvedAt ?? rhs.stoppedAt
            if lhsAt != rhsAt { return lhsAt > rhsAt }
            return lhs.id.uuidString > rhs.id.uuidString
        }
        trimmed.append(contentsOf: byEnqueueOrder.prefix(Self.maxUnconfirmedRetained))
        if byEnqueueOrder.count > Self.maxUnconfirmedRetained {
            let now = Date()
            for var abandoned in byEnqueueOrder.dropFirst(Self.maxUnconfirmedRetained) {
                abandoned.factsAbandonedAt = now
                trimmed.append(abandoned)
            }
        }

        let data: Data
        do {
            data = try Self.encoder.encode(trimmed.map { $0.cappedToLimit() })
        } catch {
            throw StoreError.writeFailed(sessionID: sessionID, detail: error.localizedDescription)
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw StoreError.writeFailed(sessionID: sessionID, detail: error.localizedDescription)
        }

        let staged = directory.appendingPathComponent(".canvas-\(UUID().uuidString).tmp")
        do {
            try Self.writeDurably(data, to: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw StoreError.writeFailed(sessionID: sessionID, detail: error.localizedDescription)
        }

        do {
            try publish(staged, url(for: sessionID))
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw StoreError.writeFailed(sessionID: sessionID, detail: error.localizedDescription)
        }

        return trimmed
    }

    /// Durable on disk before `publish` makes it visible, so a crash leaves the previous file intact.
    private static func writeDurably(_ data: Data, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let fd = open(url.path, O_WRONLY)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }

        try data.withUnsafeBytes { raw -> Void in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else { return }
            var written = 0
            while written < raw.count {
                let n = pwrite(fd, base + written, raw.count - written, off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw CocoaError(.fileWriteUnknown)
                }
                written += n
            }
        }

        guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()
}
