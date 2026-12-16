import Foundation
import Testing
@testable import Base
@testable import Work

extension ProcessGlobalStateTests {
@Suite("App-data guard")
struct AppDataGuardTests {
    static let support = "/Users/x/.canvas-mac"
    static let workspace = "/Users/x/.canvas-mac/workspace"

    func run(_ payload: [String: Any]) throws -> Int32 {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("guard.sh")
        try Data(AppDataGuard.script(supportDirectory: Self.support, workspace: Self.workspace).utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let p = Process(); p.executableURL = script
        let input = Pipe(); p.standardInput = input
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        return p.terminationStatus
    }

    func bash(_ command: String, cwd: String = workspace) throws -> Int32 {
        try run(["cwd": cwd, "tool_name": "Bash", "tool_input": ["command": command]])
    }

    @Test("Canvas's own folder is refused; the board's workspace and other folders are not")
    func refusals() throws {
        #expect(try bash("cd ~/.canvas-mac; ls repos logs model-traces") == 2)
        #expect(try bash("cat /Users/x/.canvas-mac/logs/a.jsonl") == 2)
        #expect(try bash("ls $HOME/.canvas-mac/boards") == 2)
        #expect(try bash("cd .. && ls") == 2)
        #expect(try run(["cwd": Self.workspace, "tool_name": "Read",
                         "tool_input": ["file_path": "/Users/x/.canvas-mac/model-traces/t.jsonl"]]) == 2)
        #expect(try bash("ls -la") == 0)
        #expect(try bash("cat /Users/x/.canvas-mac/workspace/notes.md") == 0)
        #expect(try bash("cd ../src", cwd: "/Users/x/code/app/web") == 0)
        #expect(try bash("grep -r foo .", cwd: "/Users/x/code/app") == 0)
    }

    @Test("debug mode attaches no guard; otherwise every tool gets it")
    func attachment() throws {
        AppDataGuard.debugMode = true
        #expect(AppDataGuard.hookPathForRun() == nil)
        AppDataGuard.debugMode = false
        var options = LookupRunner.Options()
        options.appDataGuardPath = "/Users/x/.canvas-mac/app-data-guard.sh"
        let request = LookupRequest(runID: UUID(), brief: "q", cwd: "/tmp", parentSessionID: nil)
        let args = LookupRunner.arguments(for: request, options: options)
        let index = try #require(args.firstIndex(of: "--settings"))
        let settings = try #require(try JSONSerialization.jsonObject(with: Data(args[index + 1].utf8)) as? [String: Any])
        let pre = try #require((settings["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        #expect(pre.map { $0["matcher"] as? String } == ["*"])
    }
}
}
