import Foundation
import Testing
@testable import Work

struct ArchivistResultLineTests {
    /// A fake `claude` that reads stdin, prints `line` through a quoted heredoc, then does `tail`.
    private func fakeClaude(_ line: String, tail: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fake-claude-\(UUID().uuidString)")
        let script = "#!/bin/sh\ncat >/dev/null\ncat <<'CANVAS_EOF'\n\(line)\nCANVAS_EOF\n\(tail)\n"
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }
    private let request = ArchivistRunRequest(harness: .claude, model: "claude-opus-5-5", cwd: "/tmp",
                                              prompt: "p", schema: "{}", timeout: 120)

    @Test("a run that prints its result and then hangs ends at the result line with the answer")
    func endsAtResultLine() throws {
        let binary = try fakeClaude(#"{"type":"result","subtype":"success","is_error":false,"structured_output":{"markdown":"PURPOSE: x"}}"#, tail: "sleep 60")
        let started = Date()
        let result = ArchivistAgentCLI.runClaude(request, binary: binary)
        #expect(Date().timeIntervalSince(started) < 20)
        #expect(try result.get() == #"{"markdown":"PURPOSE: x"}"#)
    }

    @Test("a result line that reports the session limit ends the run as planLimit")
    func resultLineErrorIsPlanLimit() throws {
        let binary = try fakeClaude(#"{"type":"result","subtype":"success","is_error":true,"result":"You've hit your session limit · resets 1:10am (Asia/Calcutta)"}"#, tail: "sleep 60")
        let started = Date()
        let result = ArchivistAgentCLI.runClaude(request, binary: binary)
        #expect(Date().timeIntervalSince(started) < 20)
        guard case let .failure(.planLimit(detail)) = result else { Issue.record("expected planLimit, got \(result)"); return }
        #expect(detail.contains("resets 1:10am"))
    }

    @Test("a limit reported by a process that exits nonzero is planLimit too")
    func exitWithLimit() throws {
        let binary = try fakeClaude(#"{"type":"result","is_error":true,"result":"Claude usage limit reached. Your limit will reset at 5pm."}"#, tail: "exit 1")
        guard case .failure(.planLimit) = ArchivistAgentCLI.runClaude(request, binary: binary) else {
            Issue.record("expected planLimit"); return
        }
    }

    @Test("an ordinary exit with a result still works")
    func ordinaryExit() throws {
        let binary = try fakeClaude(#"{"type":"result","is_error":false,"result":"{\"markdown\":\"m\"}"}"#, tail: "exit 0")
        #expect(try ArchivistAgentCLI.runClaude(request, binary: binary).get() == #"{"markdown":"m"}"#)
    }
}
