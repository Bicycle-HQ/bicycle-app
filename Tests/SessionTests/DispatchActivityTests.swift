import Foundation
import Testing

@testable import Runtime
@testable import Work

/// Lane 1's live feed. The monitor is driven by `poll()` directly here
/// rather than by its timer — a test that waits a second per assertion is a
/// test nobody runs.
@MainActor
@Suite("Dispatch activity")
struct DispatchActivityTests {

    private static func temporaryFile(_ contents: String = "") throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dispatch-\(UUID().uuidString).jsonl")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// One `assistant` record carrying a single `tool_use` block, in the
    /// shape Claude Code writes into a session transcript.
    private static func toolUse(_ name: String, _ input: [String: String]) -> String {
        let inputJSON = input.map { "\"\($0.key)\":\"\($0.value)\"" }.joined(separator: ",")
        return #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"\#(name)","input":{\#(inputJSON)}}]}}"# + "\n"
    }

    @Test("a tool call appended to the transcript becomes a sentence on the feed")
    func toolCallBecomesASentence() throws {
        let url = try Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let monitor = DispatchActivityMonitor()
        monitor.start(token: "T1", sessionID: "s1", transcriptPath: url.path, offset: 0)
        #expect(monitor.latest(for: "T1") == nil)

        try Self.append(Self.toolUse("Read", ["file_path": "/repo/Package.swift"]), to: url)
        monitor.poll()

        #expect(monitor.latest(for: "T1") == "Reading Package.swift")
        #expect(monitor.activity(for: "T1") == ["Reading Package.swift"])
    }

    @Test("bookkeeping lines say nothing")
    func noiseIsNotShown() throws {
        let url = try Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let monitor = DispatchActivityMonitor()
        monitor.start(token: "T1", sessionID: "s1", transcriptPath: url.path, offset: 0)

        try Self.append(#"{"type":"system","subtype":"init"}"# + "\n", to: url)
        try Self.append(#"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"# + "\n", to: url)
        try Self.append("not json at all\n", to: url)
        monitor.poll()

        #expect(monitor.activity(for: "T1") == [], "a feed of plumbing is a log, and nobody reads a log mid-conversation")
    }

    @Test("only what was written after the dispatch is attributed to it")
    func startOffsetExcludesEarlierWork() throws {
        let earlier = Self.toolUse("Read", ["file_path": "/repo/Old.swift"])
        let url = try Self.temporaryFile(earlier)
        defer { try? FileManager.default.removeItem(at: url) }

        let monitor = DispatchActivityMonitor()
        monitor.start(token: "T1", sessionID: "s1", transcriptPath: url.path,
                      offset: UInt64(earlier.utf8.count))
        monitor.poll()
        #expect(monitor.activity(for: "T1") == [])

        try Self.append(Self.toolUse("Grep", ["pattern": "ProcessRunner"]), to: url)
        monitor.poll()
        #expect(monitor.activity(for: "T1") == ["Searching for 'ProcessRunner'"])
    }

    @Test("the feed is capped at 200 lines, keeping the newest")
    func feedIsCapped() throws {
        let url = try Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let monitor = DispatchActivityMonitor()
        monitor.start(token: "T1", sessionID: "s1", transcriptPath: url.path, offset: 0)

        var bulk = ""
        for index in 0..<(DispatchActivityMonitor.maxActivityLines + 50) {
            bulk += Self.toolUse("Read", ["file_path": "/repo/File\(index).swift"])
        }
        try Self.append(bulk, to: url)
        monitor.poll()

        #expect(monitor.activity(for: "T1").count == DispatchActivityMonitor.maxActivityLines)
        #expect(monitor.latest(for: "T1") == "Reading File\(DispatchActivityMonitor.maxActivityLines + 49).swift")
    }

    @Test("stopping a token stops reading its file")
    func stopStopsReadingTheFile() throws {
        let url = try Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let monitor = DispatchActivityMonitor()
        monitor.start(token: "T1", sessionID: "s1", transcriptPath: url.path, offset: 0)
        try Self.append(Self.toolUse("Read", ["file_path": "/repo/A.swift"]), to: url)
        monitor.poll()
        #expect(monitor.latest(for: "T1") != nil)

        monitor.stop(token: "T1")
        #expect(monitor.tokens(inSession: "s1") == [], "it is no longer working")
        #expect(!monitor.isMonitoring(token: "T1"))

        try Self.append(Self.toolUse("Read", ["file_path": "/repo/B.swift"]), to: url)
        monitor.poll()
        #expect(monitor.activity(for: "T1") == ["Reading A.swift"],
                "a closed dispatch narrates nothing further — that would be the NEXT brief's work")
    }

    /// The third hand-run again: a run finishes, its row disappears, and the
    /// outcome card that replaces it does not exist yet — the digest takes
    /// about twenty seconds. For those twenty seconds the pane says nothing
    /// happened, which reads as the work having been lost.
    ///
    /// So a closed run keeps its row and its whole feed for five minutes.
    /// Long enough to cover a digest by a wide margin; short enough that a
    /// board is not a scrollback of everything it ever did.
    @Test("a finished dispatch keeps its row and feed for five minutes, then is forgotten")
    func finishedRunsAreRetained() throws {
        let url = try Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let monitor = DispatchActivityMonitor()
        monitor.start(token: "T1", sessionID: "s1", transcriptPath: url.path, offset: 0,
                      brief: "add a retry to the upload path")
        try Self.append(Self.toolUse("Read", ["file_path": "/repo/A.swift"]), to: url)
        monitor.poll()

        let closedAt = Date()
        monitor.stop(token: "T1", at: closedAt)

        #expect(monitor.isFinished(token: "T1"))
        #expect(monitor.activity(for: "T1") == ["Reading A.swift"],
                "the feed is what makes a finished row worth looking at")
        let finished = monitor.finishedRuns(inSession: "s1")
        #expect(finished.map(\.token) == ["T1"])
        #expect(finished.first?.brief == "add a retry to the upload path",
                "a row with no brief on it names nothing")

        // Still there well inside the window.
        monitor.poll(now: closedAt.addingTimeInterval(DispatchActivityMonitor.finishedRetention - 1))
        #expect(monitor.finishedRuns(inSession: "s1").count == 1)

        monitor.poll(now: closedAt.addingTimeInterval(DispatchActivityMonitor.finishedRetention + 1))
        #expect(monitor.finishedRuns(inSession: "s1").isEmpty)
        #expect(monitor.activity(for: "T1") == [])
        #expect(!monitor.isFinished(token: "T1"))
    }

    @Test("two dispatches in different sessions keep separate feeds")
    func feedsAreKeyedByToken() throws {
        let first = try Self.temporaryFile()
        let second = try Self.temporaryFile()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }

        let monitor = DispatchActivityMonitor()
        monitor.start(token: "T1", sessionID: "s1", transcriptPath: first.path, offset: 0)
        monitor.start(token: "T2", sessionID: "s2", transcriptPath: second.path, offset: 0)

        try Self.append(Self.toolUse("Read", ["file_path": "/repo/One.swift"]), to: first)
        try Self.append(Self.toolUse("Read", ["file_path": "/repo/Two.swift"]), to: second)
        monitor.poll()

        #expect(monitor.latest(for: "T1") == "Reading One.swift")
        #expect(monitor.latest(for: "T2") == "Reading Two.swift")
        #expect(monitor.tokens(inSession: "s1") == ["T1"])
    }

    @Test("every sentence is traced, so a stuck dispatch leaves a record")
    func everyLineIsTraced() throws {
        let url = try Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let monitor = DispatchActivityMonitor()
        var traced: [String] = []
        monitor.trace = { traced.append($0) }
        monitor.start(token: "T1", sessionID: "s1", transcriptPath: url.path, offset: 0)

        try Self.append(Self.toolUse("Read", ["file_path": "/repo/Package.swift"]), to: url)
        monitor.poll()

        #expect(traced == ["dispatch activity token=T1 Reading Package.swift"])
    }

    @Test("the transcript path rule matches the one Claude Code writes to")
    func transcriptPathRule() {
        let path = DispatchActivityMonitor.transcriptPath(sessionID: "abc-123", cwd: "/Users/me/repo")
        #expect(path == NSHomeDirectory() + "/.claude/projects/-Users-me-repo/abc-123.jsonl")
        #expect(DispatchActivityMonitor.transcriptPath(sessionID: "", cwd: "/Users/me/repo") == nil)
        #expect(DispatchActivityMonitor.transcriptPath(sessionID: "abc-123", cwd: "") == nil)
    }
}
