import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work

private let resultLine =
    #"{"type":"result","subtype":"success","session_id":"cursor-chat-fixture-1","result":"{\"spoken\":\"PELICAN\",\"detail\":\"ok\"}","is_error":false}"#

private let toolLine =
    #"{"type":"tool_call","subtype":"started","tool_call":{"readToolCall":{"args":{"path":"foo.swift"}}}}"#

private func fakeCursor(streamLines: [String], status: Int32 = 0) throws -> String {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("fake-cursor-\(UUID().uuidString).sh").path
    let emit = streamLines.map { line in
        let escaped = line.replacingOccurrences(of: "'", with: "'\\''")
        return "printf '%s\\n' '\(escaped)'\n"
    }.joined()
    let script = """
    #!/bin/sh
    \(emit)
    exit \(status)
    """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

@Suite(.serialized)
struct CursorRunnerTests {
    private let runID = UUID()

    private func request(resumeID: String? = nil) -> LookupRequest {
        LookupRequest(runID: runID, brief: "what is the codeword?",
                      cwd: FileManager.default.temporaryDirectory.path,
                      parentSessionID: nil, resumeID: resumeID, verb: .cursor)
    }

    @Test("cold run uses print, stream-json, and model; prompt is the last argument")
    func arguments() {
        var options = CursorRunner.Options()
        options.model = "composer-2.5"
        let args = CursorRunner.arguments(for: request(), options: options)
        #expect(args.prefix(3) == ["-p", "--output-format", "stream-json"])
        #expect(!args.contains("--resume"))
        #expect(args.contains("--model") && !args.contains("-m") && args.contains("composer-2.5"))
        #expect(!args.contains("--force"))
    }

    @Test("resume passes the board chat id")
    func argumentsResume() {
        let args = CursorRunner.arguments(
            for: request(resumeID: "chat-abc"),
            options: CursorRunner.Options())
        #expect(args.contains("--resume") && args.contains("chat-abc"))
    }

    @Test("workspace write governance adds force")
    func governanceWrite() {
        var options = CursorRunner.Options()
        options.governance = CodexSandboxMode.workspaceWrite.rawValue
        let args = CursorRunner.arguments(for: request(), options: options)
        #expect(args.contains("--force"))
    }

    @Test("a run that wants images gets the same picture rules as the other runners")
    func promptIncludesImageRules() {
        var withImages = request()
        withImages.wantsImages = true
        let prompt = CursorRunner.prompt(for: withImages)
        #expect(prompt.contains("IMAGES."))
        #expect(prompt.contains("`url`") && prompt.contains("`shows`") && prompt.contains("`source`"))
        #expect(!CursorRunner.prompt(for: request()).contains("IMAGES."))
    }

    @Test("the prompt carries the answer schema itself, not a reference to one never sent")
    func promptIncludesSchema() {
        let prompt = CursorRunner.prompt(for: request())
        #expect(prompt.contains(LookupRunner.schemaJSON))
        #expect(!prompt.contains("schema you were given"))
    }

    @Test("every cursor-agent candidate outranks every bare agent candidate")
    func candidateOrdering() {
        let paths = CursorRunner.defaultCandidateBinaries()
        let agentIndexes = paths.indices.filter { (paths[$0] as NSString).lastPathComponent == "agent" }
        let cursorIndexes = paths.indices.filter { (paths[$0] as NSString).lastPathComponent == "cursor-agent" }
        #expect(!cursorIndexes.isEmpty && !agentIndexes.isEmpty)
        if let lastCursor = cursorIndexes.last, let firstAgent = agentIndexes.first {
            #expect(lastCursor < firstAgent)
        }
    }

    @Test("voice governance is read-only: trust, never force")
    func voiceGovernanceReadOnly() {
        #expect(CursorRunner.voiceGovernanceArguments == ["--trust"])
    }

    @Test("spoken turns stream partial output and stay read-only")
    func voiceArgumentsStreamPartials() {
        let args = CursorRunner.voiceArguments(model: "composer-2.5", prompt: "hello")
        #expect(args.prefix(4) == ["-p", "--output-format", "stream-json", "--stream-partial-output"])
        #expect(args.contains("--trust"))
        #expect(!args.contains("--force"))
        #expect(args.last == "hello")
    }

    @Test("every governance mode trusts the workspace, so a headless run never stops at the trust prompt")
    func governanceAlwaysTrusts() {
        for raw in [nil] + CodexSandboxMode.allCases.map(\.rawValue) {
            #expect(CursorRunner.governanceArguments(raw: raw).contains("--trust"), "\(raw ?? "nil")")
        }
    }

    @Test("stream result parses into a lookup answer with session id")
    func answersFromResult() throws {
        let binary = try fakeCursor(streamLines: [toolLine, resultLine])
        var options = CursorRunner.Options(binaryOverride: binary)
        let activity = ActivityBox()
        let result = CursorRunner.run(request(), options: options, onActivity: activity.accept)
        guard case let .success(answer) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(answer.spoken == "PELICAN")
        #expect(answer.sessionID == "cursor-chat-fixture-1")
        #expect(activity.lines.contains { $0.contains("Reading foo.swift") })
    }

    /// agent 2026.10.16, ask mode, no `--stream-partial-output`: thinking arrives as deltas, a read is a
    /// `tool_call`, and the finished assistant line has neither `timestamp_ms` nor `model_call_id`.
    @Test("thinking, a tool call, and only the finished assistant message reach the island")
    func liveStreamShapes() throws {
        let lines = [
            #"{"type":"thinking","subtype":"delta","text":"Read","timestamp_ms":1,"session_id":"sess-1"}"#,
            #"{"type":"thinking","subtype":"delta","text":" the file.","timestamp_ms":2,"session_id":"sess-1"}"#,
            #"{"type":"thinking","subtype":"completed","timestamp_ms":3,"session_id":"sess-1"}"#,
            #"{"type":"tool_call","subtype":"started","call_id":"c1","tool_call":{"readToolCall":{"args":{"path":"/tmp/AGENTS.md"}}},"session_id":"sess-1"}"#,
            #"{"type":"tool_call","subtype":"completed","call_id":"c1","tool_call":{"readToolCall":{"result":{"success":{"content":"hello"}}}},"session_id":"sess-1"}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"partial"}]},"timestamp_ms":4,"session_id":"sess-1"}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"duplicate"}]},"model_call_id":"m1","timestamp_ms":5,"session_id":"sess-1"}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"{\"spoken\":\"ok\",\"detail\":\"done\"}"}]},"session_id":"sess-1"}"#,
            #"{"type":"result","subtype":"success","is_error":false,"result":"{\"spoken\":\"ok\",\"detail\":\"done\"}","session_id":"sess-1"}"#,
        ]
        let binary = try fakeCursor(streamLines: lines)
        let box = EventBox()
        let result = CursorRunner.run(request(), options: CursorRunner.Options(binaryOverride: binary),
                                      onRawEvent: box.accept)
        guard case let .success(answer) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(answer.spoken == "ok")
        #expect(answer.detail == "done")
        #expect(answer.sessionID == "sess-1")
        #expect(box.events.contains { if case .thinking(let text) = $0.kind { return text == "Read the file." }; return false })
        #expect(box.events.contains { if case .toolUse(let id, let name, _) = $0.kind { return id == "c1" && name == "Read" }; return false })
        #expect(box.events.contains { if case .toolResult(let id, let text, let isError) = $0.kind { return id == "c1" && text == "hello" && !isError }; return false })
        #expect(box.events.contains { if case .text(let text) = $0.kind { return text.contains("\"spoken\"") }; return false })
        #expect(!box.events.contains { if case .text(let text) = $0.kind { return text == "partial" || text == "duplicate" }; return false })
    }

    @Test("a long shell command stays valid JSON so the activity row can read it")
    func longCommandStaysJSON() throws {
        let command = String(repeating: "echo ok && ", count: 400)
        let payload: [String: Any] = [
            "type": "tool_call",
            "subtype": "started",
            "call_id": "c-long",
            "tool_call": ["shellToolCall": ["args": ["command": command]]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let line = String(decoding: data, as: UTF8.self)
        let binary = try fakeCursor(streamLines: [line, resultLine])
        let box = EventBox()
        _ = CursorRunner.run(request(), options: CursorRunner.Options(binaryOverride: binary),
                             onRawEvent: box.accept)
        let json = try #require(box.events.compactMap { event -> String? in
            if case .toolUse(_, let name, let inputJSON) = event.kind, name == "Bash" { return inputJSON }
            return nil
        }.first)
        #expect(json.count <= AgentStreamEvent.maxTextLength)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let shown = try #require(object["command"] as? String)
        #expect(command.hasPrefix(shown))
        #expect(!shown.isEmpty)
    }

    @Test("wrong verb is refused")
    func wrongRunner() {
        let bad = LookupRequest(runID: runID, brief: "x", cwd: "/tmp", parentSessionID: nil, verb: .claude)
        let result = CursorRunner.run(bad, options: CursorRunner.Options(binaryOverride: "/bin/sh"))
        #expect(result == .failure(.wrongRunner(.claude)))
    }

    @Test("missing binary is binaryNotFound")
    func binaryNotFound() {
        var options = CursorRunner.Options()
        options.candidateBinaries = ["/nonexistent/cursor-\(UUID().uuidString)"]
        let result = CursorRunner.run(request(), options: options)
        #expect(result == .failure(.binaryNotFound(.cursor)))
    }
}

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [AgentStreamEvent] = []
    func accept(_ event: AgentStreamEvent) { lock.lock(); _events.append(event); lock.unlock() }
    var events: [AgentStreamEvent] { lock.lock(); defer { lock.unlock() }; return _events }
}

private final class ActivityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    func accept(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
}

@Suite("LookupActivity cursor lines")
struct LookupActivityCursorTests {
    @Test("tool_call started reads as a short sentence")
    func toolCall() {
        let sentence = LookupActivity.describe(cursorLine: toolLine)
        #expect(sentence == "Reading foo.swift")
    }
}
