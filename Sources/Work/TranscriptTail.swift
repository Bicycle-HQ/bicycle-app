import Base
import Runtime
import KnowledgeBase
import Foundation

/// Returns each appended line once, whole: holds a trailing fragment for the next poll,
/// treats a missing file as empty, and adopts a shrunken file at its new end. No timer; `DispatchActivityMonitor` polls.
public final class TranscriptTail {

    /// A session can append megabytes between ticks.
    public static let maxBytesPerPoll = 1024 * 1024

    /// Bounds the held fragment.
    private static let maxHeldPartial = maxBytesPerPoll

    public let path: String

    public private(set) var offset: UInt64

    /// Non-zero means the feed has a hole.
    public private(set) var droppedBytes: UInt64 = 0

    private var partial = Data()

    public init(path: String, startOffset: UInt64) {
        self.path = path
        self.offset = startOffset
    }

    /// Empty lines are dropped.
    public func poll() -> [String] {
        guard let size = Self.fileSize(atPath: path) else { return [] }

        if size < offset {
            // A shorter file is a different file; adopt its end rather than replay records.
            offset = size
            partial = Data()
            return []
        }
        guard size > offset else { return [] }

        var skippedIntoALine = false
        var wanted = size - offset
        if wanted > UInt64(Self.maxBytesPerPoll) {
            // Keep the newest megabyte: the feed shows what it is doing now.
            let skip = wanted - UInt64(Self.maxBytesPerPoll)
            offset += skip
            droppedBytes += skip
            partial = Data()
            skippedIntoALine = true
            wanted = UInt64(Self.maxBytesPerPoll)
        }

        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return [] }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: offset) } catch { return [] }
        guard let chunk = try? handle.read(upToCount: Int(wanted)), !chunk.isEmpty else { return [] }
        offset += UInt64(chunk.count)

        var buffer = partial + chunk
        partial = Data()

        if skippedIntoALine {
            // The seek landed mid-record; drop up to the first newline.
            guard let firstNewline = buffer.firstIndex(of: UInt8(ascii: "\n")) else { return [] }
            buffer = Data(buffer[buffer.index(after: firstNewline)...])
        }

        var lines: [String] = []
        var start = buffer.startIndex
        while let newline = buffer[start...].firstIndex(of: UInt8(ascii: "\n")) {
            if newline > start {
                lines.append(String(decoding: buffer[start..<newline], as: UTF8.self))
            }
            start = buffer.index(after: newline)
        }

        let remainder = buffer[start...]
        partial = remainder.count > Self.maxHeldPartial ? Data() : Data(remainder)
        return lines
    }

    private static func fileSize(atPath path: String) -> UInt64? {
        guard !path.isEmpty,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber
        else { return nil }
        return size.uint64Value
    }
}
