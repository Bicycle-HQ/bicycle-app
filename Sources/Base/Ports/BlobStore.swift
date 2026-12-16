import Foundation
import Synchronization

/// Whole files of bytes by key. A key is a relative `/`-separated path with no `.`/`..` and no leading `/`.
/// A write replaces the whole value atomically.
public protocol BlobStore: Sendable {
    /// Nil when nothing is stored.
    func read(_ key: String) async throws -> Data?
    func write(_ data: Data, key: String) async throws
    /// A missing key is not an error.
    func delete(_ key: String) async throws
    /// Sorted. `""` lists all.
    func list(prefix: String) async throws -> [String]
}

public enum BlobStoreError: Error, Sendable, Equatable, LocalizedError {
    case invalidKey(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidKey(key): return "Not a blob key: \"\(key)\""
        }
    }
}

public enum BlobKey {
    public static func isValid(_ key: String) -> Bool {
        guard !key.isEmpty, !key.hasPrefix("/"), !key.contains("\\"), !key.contains("\0") else { return false }
        return key.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    public static func checked(_ key: String) throws -> String {
        guard isValid(key) else { throw BlobStoreError.invalidKey(key) }
        return key
    }
}

/// For tests and hosts with nowhere to persist.
public final class MemoryBlobStore: BlobStore {
    private let blobs: Mutex<[String: Data]>

    public init(_ blobs: [String: Data] = [:]) {
        self.blobs = Mutex(blobs)
    }

    public func read(_ key: String) async throws -> Data? {
        let key = try BlobKey.checked(key)
        return blobs.withLock { $0[key] }
    }

    public func write(_ data: Data, key: String) async throws {
        let key = try BlobKey.checked(key)
        blobs.withLock { $0[key] = data }
    }

    public func delete(_ key: String) async throws {
        let key = try BlobKey.checked(key)
        _ = blobs.withLock { $0.removeValue(forKey: key) }
    }

    public func list(prefix: String) async throws -> [String] {
        blobs.withLock { $0.keys.filter { $0.hasPrefix(prefix) }.sorted() }
    }
}
