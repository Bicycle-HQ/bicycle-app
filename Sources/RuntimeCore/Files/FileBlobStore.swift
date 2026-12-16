import Base
import Foundation

/// Writes are atomic (temp file + rename), except on WASI, which has no temporary files.
public struct FileBlobStore: BlobStore {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func url(for key: String) throws -> URL {
        root.appendingPathComponent(try BlobKey.checked(key), isDirectory: false)
    }

    public func read(_ key: String) async throws -> Data? {
        let url = try url(for: key)
        do {
            return try Data(contentsOf: url)
        } catch let error as NSError where Self.isMissing(error) {
            return nil
        }
    }

    public func write(_ data: Data, key: String) async throws {
        let url = try url(for: key)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: .atomicWhereSupported)
    }

    public func delete(_ key: String) async throws {
        let url = try url(for: key)
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as NSError where Self.isMissing(error) {
            return
        }
    }

    public func list(prefix: String) async throws -> [String] {
        keys(prefix: prefix)
    }

    /// Synchronous because `FileManager`'s enumerator cannot be iterated from an async context.
    private func keys(prefix: String) -> [String] {
        let base = root.standardizedFileURL.path
        let rootPath = base.hasSuffix("/") ? base : base + "/"
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var keys: [String] = []
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(rootPath) else { continue }
            let key = String(path.dropFirst(rootPath.count))
            if key.hasPrefix(prefix), BlobKey.isValid(key) { keys.append(key) }
        }
        return keys.sorted()
    }

    private static func isMissing(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
           error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOENT) {
            return true
        }
        return error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    }
}
