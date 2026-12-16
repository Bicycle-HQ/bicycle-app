import CryptoKit
import Foundation
import Testing
import Base
@testable import TelemetryKit

/// The local debug log: layout, rotation, retention, runaway guard.
struct JSONLFileSinkTests {

    /// 2026-10-24 10:00:00 UTC.
    static let start = Date(timeIntervalSince1970: 1_792_836_000)
    static let gmt = TimeZone(identifier: "GMT")!

    static func sink(_ dir: TempDir, clock: TestClock, limits: JSONLFileSink.Limits = .init(),
                     sessionId: UUID = UUID()) -> JSONLFileSink {
        JSONLFileSink(root: dir.url, sessionId: sessionId, isEnabled: true,
                      now: clock.closure, timeZone: gmt, limits: limits)
    }

    static func logs(_ dir: TempDir) -> URL { dir.url.appendingPathComponent("logs", isDirectory: true) }

    static func contents(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    static func lines(_ url: URL) -> [[String: Any]] {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    static func folderName(_ path: String, _ last: String) -> String {
        let hex = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return last + "-" + hex.prefix(6)
    }

    static func write(_ url: URL, bytes: Int, modified: Date) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0x61, count: bytes))
        try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    @Test func linesWithoutAFolderGoToApp() {
        let dir = TempDir(); defer { dir.remove() }
        let session = UUID()
        let sink = Self.sink(dir, clock: TestClock(Self.start), sessionId: session)
        sink.write("[canvas] hello\n")
        let file = Self.logs(dir).appendingPathComponent("_app/saral-2026-10-24.jsonl")
        let lines = Self.lines(file)
        #expect(lines.count == 1)
        #expect(lines.first?["channel"] as? String == "trace")
        #expect(lines.first?["msg"] as? String == "[canvas] hello")
        #expect(lines.first?["ts"] as? String == "2026-10-24T10:00:00.000Z")
        #expect(lines.first?["sessionId"] as? String == session.uuidString.lowercased())
        let raw = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        #expect(raw.hasPrefix(#"{"ts":"#))
    }

    @Test func traceChannelBecomesTheChannelFieldWithoutThePrefix() {
        let dir = TempDir(); defer { dir.remove() }
        let sink = Self.sink(dir, clock: TestClock(Self.start))
        let tracer: any Tracer = sink
        tracer.write("[canvas voice debug] barge-in\n", channel: .voiceDebug)
        tracer.write("[canvas] plain\n", channel: .canvas)
        tracer.write("no prefix\n", channel: .frame)
        let lines = Self.lines(Self.logs(dir).appendingPathComponent("_app/saral-2026-10-24.jsonl"))
        #expect(lines.map { $0["channel"] as? String } == ["voiceDebug", "canvas", "frame"])
        #expect(lines.map { $0["msg"] as? String } == ["barge-in", "plain", "no prefix"])
    }

    @Test func folderDirectoryIsNamedAndRemembersItsPath() throws {
        let dir = TempDir(); defer { dir.remove() }
        let sink = Self.sink(dir, clock: TestClock(Self.start))
        let path = "/Users/x/My Repo!"
        let board = UUID(), turn = UUID()
        sink.setContext(folder: path, boardId: board, boardName: "Plan", turnId: turn)
        sink.write("line", channel: "voice")
        let folder = Self.logs(dir).appendingPathComponent(Self.folderName(path, "My_Repo_"))
        #expect(try String(contentsOf: folder.appendingPathComponent("folder.txt"), encoding: .utf8) == path)
        let line = try #require(Self.lines(folder.appendingPathComponent("saral-2026-10-24.jsonl")).first)
        #expect(line["channel"] as? String == "voice")
        #expect(line["turnId"] as? String == turn.uuidString.lowercased())
        #expect(line["boardId"] as? String == board.uuidString.lowercased())
        #expect(line["boardName"] as? String == "Plan")
        #expect(line["repo"] as? String == path)
    }

    @Test func aTurnStaysInTheFolderItStartedIn() {
        let dir = TempDir(); defer { dir.remove() }
        let sink = Self.sink(dir, clock: TestClock(Self.start))
        let turn = UUID()
        sink.setContext(folder: "/a/one", boardId: nil, boardName: nil, turnId: turn)
        sink.setContext(folder: "/a/two", boardId: nil, boardName: nil, turnId: turn)
        sink.write("in turn", channel: "voice")
        sink.setContext(folder: "/a/two", boardId: nil, boardName: nil, turnId: nil)
        sink.write("after", channel: "voice")
        let one = Self.logs(dir).appendingPathComponent(Self.folderName("/a/one", "one") + "/saral-2026-10-24.jsonl")
        let two = Self.logs(dir).appendingPathComponent(Self.folderName("/a/two", "two") + "/saral-2026-10-24.jsonl")
        #expect(Self.lines(one).map { $0["msg"] as? String } == ["in turn"])
        #expect(Self.lines(two).map { $0["msg"] as? String } == ["after"])
    }

    @Test func writeTurnKeepsTheFullLocalRecord() throws {
        let dir = TempDir(); defer { dir.remove() }
        let sink = Self.sink(dir, clock: TestClock(Self.start))
        let turn = UUID()
        sink.setContext(folder: "/Users/x/acme-private", boardId: nil, boardName: "Secret Plan", turnId: turn)
        sink.writeTurn(TurnSample(turnId: turn, silenceMs: 200, stopToFinalMs: 90, end: .audio))
        let folder = Self.logs(dir).appendingPathComponent(Self.folderName("/Users/x/acme-private", "acme-private"))
        let line = try #require(Self.lines(folder.appendingPathComponent("saral-2026-10-24.jsonl")).first)
        #expect(line["channel"] as? String == "turn")
        #expect(line["boardName"] as? String == "Secret Plan")
        #expect(line["repo"] as? String == "/Users/x/acme-private")
        let record = try #require(line["turn"] as? [String: Any])
        #expect(record["end"] as? String == "audio")
        #expect(record["silenceMs"] as? Int == 200)
        #expect(record["stopToFinalMs"] as? Int == 90)
    }

    @Test func disabledWritesNothing() {
        let dir = TempDir(); defer { dir.remove() }
        let sink = JSONLFileSink(root: dir.url, sessionId: UUID(), isEnabled: false,
                                 now: TestClock(Self.start).closure, timeZone: Self.gmt)
        #expect(!sink.isEnabled)
        sink.write("dropped\n")
        #expect(Self.contents(Self.logs(dir).appendingPathComponent("_app")).isEmpty)
        sink.isEnabled = true
        sink.write("kept\n")
        #expect(Self.contents(Self.logs(dir).appendingPathComponent("_app")) == ["saral-2026-10-24.jsonl"])
    }

    @Test func sizeRotationNeverSplitsALine() {
        let dir = TempDir(); defer { dir.remove() }
        let sink = Self.sink(dir, clock: TestClock(Self.start), limits: .init(maxFileBytes: 400))
        let message = String(repeating: "x", count: 100)
        for _ in 0..<10 { sink.write(message, channel: "voice") }
        let app = Self.logs(dir).appendingPathComponent("_app")
        let files = Self.contents(app)
        #expect(files.contains("saral-2026-10-24.jsonl"))
        #expect(files.contains("saral-2026-10-24.1.jsonl"))
        #expect(files.count > 2)
        var total = 0
        for file in files {
            let url = app.appendingPathComponent(file)
            let data = (try? Data(contentsOf: url)) ?? Data()
            #expect(data.count <= 400)
            #expect(data.last == 0x0a)
            let raw = String(decoding: data, as: UTF8.self).split(separator: "\n")
            #expect(Self.lines(url).count == raw.count)
            total += raw.count
        }
        #expect(total == 10)
    }

    @Test func dayRotationAtMidnight() {
        let dir = TempDir(); defer { dir.remove() }
        let clock = TestClock(Self.start)
        let sink = Self.sink(dir, clock: clock)
        sink.write("today", channel: "voice")
        clock.advance(14 * 3600 + 1)
        sink.write("tomorrow", channel: "voice")
        let app = Self.logs(dir).appendingPathComponent("_app")
        #expect(Self.contents(app) == ["saral-2026-10-24.jsonl", "saral-2026-10-25.jsonl"])
        #expect(Self.lines(app.appendingPathComponent("saral-2026-10-25.jsonl")).first?["msg"] as? String == "tomorrow")
    }

    @Test func retentionByAgeRemovesOldFilesAndEmptyFolders() {
        let dir = TempDir(); defer { dir.remove() }
        let logs = Self.logs(dir)
        let old = logs.appendingPathComponent("old-abc123")
        Self.write(old.appendingPathComponent("saral-2026-10-10.jsonl"), bytes: 10, modified: Self.start.addingTimeInterval(-10 * 86400))
        Self.write(old.appendingPathComponent("folder.txt"), bytes: 5, modified: Self.start)
        let fresh = logs.appendingPathComponent("new-def456/saral-2026-10-23.jsonl")
        Self.write(fresh, bytes: 10, modified: Self.start.addingTimeInterval(-86400))
        try? FileManager.default.createDirectory(at: logs.appendingPathComponent("empty-000000"), withIntermediateDirectories: true)
        _ = Self.sink(dir, clock: TestClock(Self.start))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(!FileManager.default.fileExists(atPath: logs.appendingPathComponent("empty-000000").path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test func retentionBySizeRemovesTheOldestFirst() {
        let dir = TempDir(); defer { dir.remove() }
        let logs = Self.logs(dir)
        let a = logs.appendingPathComponent("a-111111/saral-2026-10-24.jsonl")
        let b = logs.appendingPathComponent("b-222222/saral-2026-10-24.jsonl")
        let c = logs.appendingPathComponent("a-111111/saral-2026-10-24.1.jsonl")
        Self.write(a, bytes: 100, modified: Self.start.addingTimeInterval(-3 * 3600))
        Self.write(b, bytes: 100, modified: Self.start.addingTimeInterval(-2 * 3600))
        Self.write(c, bytes: 100, modified: Self.start.addingTimeInterval(-1 * 3600))
        _ = Self.sink(dir, clock: TestClock(Self.start), limits: .init(maxTotalBytes: 250))
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(FileManager.default.fileExists(atPath: b.path))
        #expect(FileManager.default.fileExists(atPath: c.path))
    }

    @Test func retentionRunsAfterRotation() {
        let dir = TempDir(); defer { dir.remove() }
        let clock = TestClock(Self.start)
        let sink = Self.sink(dir, clock: clock, limits: .init(maxFileBytes: 300, maxTotalBytes: 700))
        let message = String(repeating: "y", count: 100)
        for _ in 0..<30 {
            clock.advance(1)
            sink.write(message, channel: "voice")
        }
        let app = Self.logs(dir).appendingPathComponent("_app")
        let total = Self.contents(app).reduce(0) {
            $0 + (((try? FileManager.default.attributesOfItem(atPath: app.appendingPathComponent($1).path))?[.size] as? Int) ?? 0)
        }
        #expect(total <= 700 + 300)
        #expect(!Self.contents(app).contains("saral-2026-10-24.jsonl"))
    }

    @Test func runawayTurnIsCutWithOneMarker() {
        let dir = TempDir(); defer { dir.remove() }
        let sink = Self.sink(dir, clock: TestClock(Self.start), limits: .init(maxTurnBytes: 700))
        let turn = UUID()
        sink.setContext(folder: nil, boardId: nil, boardName: nil, turnId: turn)
        let message = String(repeating: "z", count: 100)
        for _ in 0..<10 { sink.write(message, channel: "voice") }
        sink.setContext(folder: nil, boardId: nil, boardName: nil, turnId: nil)
        sink.write("next", channel: "voice")
        let lines = Self.lines(Self.logs(dir).appendingPathComponent("_app/saral-2026-10-24.jsonl"))
        let kept = lines.filter { $0["msg"] as? String == message }.count
        let markers = lines.filter { $0["dropped"] != nil }
        #expect(kept > 0 && kept < 10)
        #expect(markers.count == 1)
        #expect(markers.first?["dropped"] as? Int == 10 - kept)
        #expect(markers.first?["turnId"] as? String == turn.uuidString.lowercased())
        #expect(lines.last?["msg"] as? String == "next")
    }

    @Test func permissionsAreOwnerOnly() throws {
        let dir = TempDir(); defer { dir.remove() }
        let sink = Self.sink(dir, clock: TestClock(Self.start))
        sink.setContext(folder: "/p/q", boardId: nil, boardName: nil, turnId: nil)
        sink.write("x", channel: "voice")
        let folder = Self.logs(dir).appendingPathComponent(Self.folderName("/p/q", "q"))
        let fm = FileManager.default
        #expect(try fm.attributesOfItem(atPath: Self.logs(dir).path)[.posixPermissions] as? Int == 0o700)
        #expect(try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
        let file = folder.appendingPathComponent("saral-2026-10-24.jsonl")
        #expect(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    }
}
