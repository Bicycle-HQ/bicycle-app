import Base
import Foundation
import Synchronization

/// For hosts with asynchronous storage (web IndexedDB). Memories are held in memory and persisted
/// in the background, in order, since the protocol is synchronous; `flush` waits for them.
public final class BlobWorkingMemoryStore: WorkingMemoryStore, @unchecked Sendable {
    public static let keyPrefix = "working-memory/"

    public let sessionFacts: FactStore
    private let blobs: any BlobStore
    private let trace: @Sendable (String) -> Void

    private struct Held {
        var memories: [UUID: WorkingMemory] = [:]
        /// Read as `unreadable` until a write replaces them.
        var unreadable: [UUID: String] = [:]
        /// Each new persistence task waits for this one.
        var tail: Task<Void, Never>?
    }

    private let held = Mutex(Held())

    private init(blobs: any BlobStore, sessionFacts: FactStore, trace: @escaping @Sendable (String) -> Void) {
        self.blobs = blobs
        self.sessionFacts = sessionFacts
        self.trace = trace
    }

    public static func open(
        blobs: any BlobStore,
        sessionFacts: FactStore,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) async throws -> BlobWorkingMemoryStore {
        let store = BlobWorkingMemoryStore(blobs: blobs, sessionFacts: sessionFacts, trace: trace)
        var loaded = Held()
        for key in try await blobs.list(prefix: keyPrefix) {
            guard let boardID = boardID(fromKey: key), let data = try await blobs.read(key) else { continue }
            do {
                loaded.memories[boardID] = try decoder.decode(WorkingMemory.self, from: data)
            } catch {
                loaded.unreadable[boardID] = error.localizedDescription
            }
        }
        store.held.withLock { $0 = loaded }
        return store
    }

    public static func key(for boardID: UUID) -> String {
        keyPrefix + boardID.uuidString + ".json"
    }

    static func boardID(fromKey key: String) -> UUID? {
        guard key.hasPrefix(keyPrefix), key.hasSuffix(".json") else { return nil }
        return UUID(uuidString: String(key.dropFirst(keyPrefix.count).dropLast(".json".count)))
    }

    // MARK: WorkingMemoryStore

    public func readMemoryRecord(boardID: UUID) throws -> WorkingMemory? {
        try held.withLock { held in
            if let detail = held.unreadable[boardID] {
                throw WorkingMemoryStoreError.unreadable(boardID: boardID, detail: detail)
            }
            return held.memories[boardID]
        }
    }

    public func writeMemoryRecord(_ memory: WorkingMemory, expectedVersion: Int) throws {
        let data: Data
        do {
            data = try Self.encoder.encode(memory)
        } catch {
            throw WorkingMemoryStoreError.writeFailed(boardID: memory.boardID, detail: error.localizedDescription)
        }
        try held.withLock { held in
            if let detail = held.unreadable[memory.boardID] {
                throw WorkingMemoryStoreError.unreadable(boardID: memory.boardID, detail: detail)
            }
            let found = held.memories[memory.boardID]?.version ?? 0
            guard found == expectedVersion else {
                throw WorkingMemoryStoreError.staleVersion(
                    boardID: memory.boardID, expected: expectedVersion, found: found)
            }
            held.memories[memory.boardID] = memory
            persist(&held, boardID: memory.boardID, what: "write") { blobs in
                try await blobs.write(data, key: Self.key(for: memory.boardID))
            }
        }
    }

    public func deleteMemoryRecord(boardID: UUID) throws {
        held.withLock { held in
            let had = held.memories.removeValue(forKey: boardID) != nil
            let wasUnreadable = held.unreadable.removeValue(forKey: boardID) != nil
            guard had || wasUnreadable else { return }
            persist(&held, boardID: boardID, what: "delete") { blobs in
                try await blobs.delete(Self.key(for: boardID))
            }
        }
    }

    public func flush() async {
        await held.withLock { $0.tail }?.value
    }

    // MARK: Persistence

    private func persist(_ held: inout Held, boardID: UUID, what: String,
                         _ operation: @escaping @Sendable (any BlobStore) async throws -> Void) {
        let previous = held.tail
        let blobs = self.blobs
        let trace = self.trace
        held.tail = Task {
            await previous?.value
            do {
                try await operation(blobs)
            } catch {
                trace("working memory \(what) failed board=\(boardID.uuidString.prefix(8)): "
                      + error.localizedDescription)
            }
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}
