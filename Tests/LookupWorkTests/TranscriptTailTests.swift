import Foundation
import Testing

@testable import Work

/// The reader under lane 1's live feed. Every case here is one way a
/// transcript file misbehaves while something is appending to it: a line
/// half-written, a file that does not exist yet, a file that shrank, a
/// session that dumped megabytes between two ticks.
@Suite("Transcript tail")
struct TranscriptTailTests {

    /// A fresh file per test, deleted afterwards.
    private static func temporaryFile(_ contents: String = "") throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tail-\(UUID().uuidString).jsonl")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    @Test("each poll returns only the lines appended since the last one")
    func returnsOnlyNewLines() throws {
        let url = try Self.temporaryFile("first\n")
        defer { try? FileManager.default.removeItem(at: url) }
        let tail = TranscriptTail(path: url.path, startOffset: 0)

        #expect(tail.poll() == ["first"])

        try Self.append("second\nthird\n", to: url)
        #expect(tail.poll() == ["second", "third"])

        // Nothing appended since: a poll must not hand back what it already did.
        #expect(tail.poll() == [])
    }

    @Test("the start offset hides everything written before the dispatch")
    func startOffsetSkipsHistory() throws {
        let existing = "before\n"
        let url = try Self.temporaryFile(existing)
        defer { try? FileManager.default.removeItem(at: url) }

        let tail = TranscriptTail(path: url.path, startOffset: UInt64(existing.utf8.count))
        #expect(tail.poll() == [])

        try Self.append("after\n", to: url)
        #expect(tail.poll() == ["after"])
    }

    @Test("a half-written line is held until its newline arrives")
    func holdsPartialTrailingLine() throws {
        let url = try Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let tail = TranscriptTail(path: url.path, startOffset: 0)

        try Self.append("{\"type\":\"assi", to: url)
        #expect(tail.poll() == [], "half a JSON object is not a record")

        try Self.append("stant\"}\n", to: url)
        #expect(tail.poll() == ["{\"type\":\"assistant\"}"])
    }

    @Test("a transcript that does not exist yet reads as nothing, then catches up")
    func missingFileIsNotAnError() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tail-missing-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let tail = TranscriptTail(path: url.path, startOffset: 0)

        #expect(tail.poll() == [], "the session may not have written its transcript yet")

        try "late\n".write(to: url, atomically: true, encoding: .utf8)
        #expect(tail.poll() == ["late"])
    }

    @Test("a file that shrank is picked up from its new end, never re-read")
    func neverReadsBackwards() throws {
        let url = try Self.temporaryFile("a\nb\n")
        defer { try? FileManager.default.removeItem(at: url) }
        let tail = TranscriptTail(path: url.path, startOffset: 0)
        #expect(tail.poll() == ["a", "b"])

        // Compaction or rotation: the same path is now a shorter file.
        try "c\n".write(to: url, atomically: true, encoding: .utf8)
        let lines = tail.poll()
        #expect(!lines.contains("a"), "already-delivered bytes must never come back")
        #expect(!lines.contains("b"))
    }

    @Test("one poll reads at most a megabyte, and says how much it skipped past")
    func capsASinglePollAndReportsTheDrop() throws {
        let url = try Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let tail = TranscriptTail(path: url.path, startOffset: 0)

        // Two megabytes between ticks. A session that dumps this much is not
        // worth reading in full: the feed answers "what is it doing NOW".
        let filler = String(repeating: "x", count: 99) + "\n"
        var bulk = ""
        for _ in 0..<20_000 { bulk += filler }
        bulk += "LAST\n"
        try Self.append(bulk, to: url)

        let lines = tail.poll()
        #expect(tail.droppedBytes > 0, "the skip must be recorded, not silent")
        #expect(lines.count < 20_000, "the poll is capped")
        #expect(lines.last == "LAST", "the cap keeps the newest end, which is the useful one")
    }
}
