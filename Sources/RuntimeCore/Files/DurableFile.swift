#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Same write and lock discipline as `CanvasStore`'s private versions, which deliberately stay separate.
public enum DurableFile {

    public enum WriteError: Error, Sendable, Equatable {
        case createFailed
        case openFailed(errno: Int32)
        case writeFailed(errno: Int32)
        case syncFailed(errno: Int32)
    }

    public enum LockError: Error, Sendable, Equatable {
        case openFailed(errno: Int32)
        case lockFailed(errno: Int32)
    }

    /// Truncates an existing file: stage to a fresh unique temp path, then rename into place.
    public static func writeDurably(_ data: Data, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw WriteError.createFailed
        }
        let fd = open(url.path, O_WRONLY)
        guard fd >= 0 else { throw WriteError.openFailed(errno: errno) }
        defer { close(fd) }

        try data.withUnsafeBytes { raw -> Void in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else { return }
            var written = 0
            while written < raw.count {
                let n = pwrite(fd, base + written, raw.count - written, off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WriteError.writeFailed(errno: errno)
                }
                written += n
            }
        }

        guard fsync(fd) == 0 else { throw WriteError.syncFailed(errno: errno) }
    }

    /// Lock lives on a separate file; the parent directory must already exist.
    public static func withLock<T>(at lockURL: URL, _ body: () throws -> T) throws -> T {
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw LockError.openFailed(errno: errno)
        }
        defer { close(fd) }   // closing releases the lock, including on a throw

        #if !os(WASI)
        guard flock(fd, LOCK_EX) == 0 else {
            throw LockError.lockFailed(errno: errno)
        }
        defer { _ = flock(fd, LOCK_UN) }
        #endif
        // WASI has no `flock`; the web host runs one active tab, so nothing else holds the file.

        return try body()
    }
}
