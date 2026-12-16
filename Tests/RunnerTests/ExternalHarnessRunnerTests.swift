import Foundation
import Testing
@testable import Base
@testable import Work

@Suite("External harness JSON streams")
struct ExternalHarnessRunnerTests {
    private func request(_ id: HarnessID, resume: String? = nil) -> LookupRequest {
        LookupRequest(runID: UUID(), brief: "reply ok", cwd: FileManager.default.temporaryDirectory.path,
                             parentSessionID: nil, resumeID: resume, verb: id)
    }

    private func fixture(_ line: String) throws -> URL {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-harness-fixture-\(UUID().uuidString)")
        let script = "#!/bin/sh\nprintf '%s\\n' '\(line)'\n"
        try script.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path
    }

    @Test("OpenCode's last text part becomes an answer with its session")
    func openCodeAnswer() throws {
        let line = #"{"type":"text","sessionID":"ses_test","part":{"text":"{\"spoken\":\"ok\",\"detail\":\"done\"}"}}"#
        let binary = try fixture(line)
        defer { try? FileManager.default.removeItem(at: binary) }
        let result = OpenCodeHarness(binaryOverride: binary.path).run(request(.opencode),
            settings: HarnessRunSettings(model: "default"), cancellation: nil,
            permissionHandler: nil, onActivity: nil, onRawEvent: nil)
        guard case let .success(answer) = result else {
            Issue.record("OpenCode result: \(result)")
            return
        }
        #expect(answer.spoken == "ok")
        #expect(answer.detail == "done")
        #expect(answer.sessionID == "ses_test")
    }

    @Test("Pi's completed assistant message becomes an answer on its pinned session")
    func piAnswer() throws {
        let line = #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"{\"spoken\":\"ok\",\"detail\":\"done\"}"}],"stopReason":"stop"}}"#
        let binary = try fixture(line)
        defer { try? FileManager.default.removeItem(at: binary) }
        let run = request(.pi)
        let result = PiHarness(binaryOverride: binary.path).run(run,
            settings: HarnessRunSettings(model: "default"), cancellation: nil,
            permissionHandler: nil, onActivity: nil, onRawEvent: nil)
        guard case let .success(answer) = result else {
            Issue.record("Pi result: \(result)")
            return
        }
        #expect(answer.spoken == "ok")
        #expect(answer.sessionID == run.sessionID)
    }

    @Test("CLI flags preserve the harness's chosen model and continuation")
    func arguments() {
        let openCode = ExternalHarnessRunner.arguments(.opencode, request: request(.opencode, resume: "ses_1"),
            settings: HarnessRunSettings(model: "provider/model", effort: "high"))
        #expect(openCode.contains("--session"))
        #expect(openCode.contains("ses_1"))
        #expect(openCode.contains("--variant"))
        let pi = ExternalHarnessRunner.arguments(.pi, request: request(.pi, resume: "pi_1"),
            settings: HarnessRunSettings(model: "provider/model", effort: "high"))
        #expect(pi.contains("--session-id"))
        #expect(pi.contains("pi_1"))
        #expect(pi.contains("--thinking"))
    }
}
