import RuntimeCore
import Crypto
import Foundation

/// Reads are not errors: a missing or corrupt entry is "no cache yet" and the session stays `.pending`.
public enum MetadataCacheError: Error, Sendable, Equatable, LocalizedError {
    case writeFailed(key: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case let .writeFailed(key, detail):
            return "Could not write the metadata cache for \(key): \(detail)"
        }
    }
}

/// Per-repo `MetadataBlock` cache, so every session on the same repo seeds from the same bytes.
public struct MetadataCache: Sendable {
    public let directory: URL

    /// Atomic replace: a reader sees the old or new file, never a torn write. Injectable for tests.
    public var publish: @Sendable (URL, URL) throws -> Void = { staged, target in
        _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
    }

    public init(directory: URL = SupportDirectories.supportDirectory
        .appendingPathComponent("facts", isDirectory: true)
        .appendingPathComponent("repos", isDirectory: true)
    ) {
        self.directory = directory
    }

    // MARK: - Keying

    /// SHA-256 of the git common dir (or the standardized path outside git), so linked worktrees
    /// share a key while independent clones do not.
    public static func key(forRepoPath repoPath: String) -> String {
        let repoRoot = URL(fileURLWithPath: repoPath).standardizedFileURL
        let source = GitObjectReader.commonDir(forRepoAt: repoRoot)?.standardizedFileURL.path
            ?? repoRoot.path
        let digest = SHA256.hash(data: Data(source.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func url(forRepoPath repoPath: String) -> URL {
        directory.appendingPathComponent("\(Self.key(forRepoPath: repoPath)).json")
    }

    // MARK: - Read

    /// `nil` for missing or undecodable: a best-effort accelerator. No lock needed: writes publish by atomic rename.
    public func load(repoPath: String) -> MetadataBlock? {
        guard let data = try? Data(contentsOf: url(forRepoPath: repoPath)) else { return nil }
        return try? Self.decoder.decode(MetadataBlock.self, from: data)
    }

    // MARK: - Write

    /// Performs no validation; call only with a fully parsed, source-resolved, in-budget block.
    public func store(_ block: MetadataBlock, forRepoPath repoPath: String) throws {
        let key = Self.key(forRepoPath: repoPath)
        let data: Data
        do {
            data = try Self.encoder.encode(block)
        } catch {
            throw MetadataCacheError.writeFailed(key: key, detail: error.localizedDescription)
        }
        try writeStaged(data, to: url(forRepoPath: repoPath), key: key)
    }

    private func writeStaged(_ data: Data, to target: URL, key: String) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw MetadataCacheError.writeFailed(key: key, detail: error.localizedDescription)
        }

        let staged = directory.appendingPathComponent(".metadatacache-\(UUID().uuidString).tmp")
        do {
            try DurableFile.writeDurably(data, to: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw MetadataCacheError.writeFailed(key: key, detail: "durable write failed: \(error)")
        }

        do {
            try publish(staged, target)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw MetadataCacheError.writeFailed(key: key, detail: error.localizedDescription)
        }
    }

    // MARK: - Coding

    /// `.sortedKeys` keeps a round trip byte-identical.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}
