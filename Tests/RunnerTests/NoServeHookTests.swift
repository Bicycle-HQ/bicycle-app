import Foundation
import Testing
@testable import Base
@testable import Work

enum NoServeHookCases {
    static let cases: [(String, Bool)] = [
        ("pnpm dev", true), ("npm run dev", true), ("cd apps/web && yarn start", true),
        ("PORT=3000 bun run dev", true), ("npx vite --port 5173", true), ("python3 -m http.server 8000", true),
        ("/usr/bin/python3 -m http.server 8766 >/dev/null 2>&1 & sleep 1", true),
        ("next dev", true), ("vite", true), ("node server.js &", true), ("nohup pnpm preview", true),
        ("setsid node server.js", true), ("node server.js & disown", true),
        ("echo \"hi\" && npm run dev", true), ("cd site\nnpm run dev", true),
        ("pnpm build", false), ("npm test", false), ("git status", false), ("ls -la", false),
        ("grep -r \"npm run dev\" README.md", false), ("pnpm install", false), ("vite build", false),
        ("make build 2>&1 | tee log", false), ("npm test &> out.txt", false),
        ("git pull && git push", false), ("pnpm devtools", false),
    ]
}

@Suite("No-serve hook")
struct NoServeHookTests {
    @Test("server starts and background jobs are refused; ordinary commands are not",
          arguments: NoServeHookCases.cases)
    func matcherTable(command: String, refused: Bool) {
        #expect((ServerCommandMatcher.refusal(command: command, runInBackground: false) != nil) == refused, "\(command)")
    }

    @Test("run_in_background is refused whatever the command")
    func backgroundRefused() {
        #expect(ServerCommandMatcher.refusal(command: "sleep 1", runInBackground: true) != nil)
    }

    @Test("a Claude run carries the hook as per-run settings; no path, no flag")
    func claudeArguments() throws {
        var options = LookupRunner.Options()
        options.noServeHookPath = "/Users/x/.canvas-mac/no-serve-hook.sh"
        let request = LookupRequest(runID: UUID(), brief: "q", cwd: "/tmp", parentSessionID: nil)
        let args = LookupRunner.arguments(for: request, options: options)
        let index = try #require(args.firstIndex(of: "--settings"))
        let settings = try #require(try JSONSerialization.jsonObject(with: Data(args[index + 1].utf8)) as? [String: Any])
        let pre = try #require((settings["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        #expect(pre.first?["matcher"] as? String == "Bash")
        options.noServeHookPath = nil
        #expect(!LookupRunner.arguments(for: request, options: options).contains("--settings"))
    }
}

extension ProcessGlobalStateTests {
@Suite("No-serve hook script")
struct NoServeHookScriptTests {
    @Test("the generated script agrees with the matcher on real PreToolUse JSON, for every case")
    func scriptAgreesWithMatcher() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("no-serve-hook.sh")
        try Data(NoServeHook.script().utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        func run(_ payload: [String: Any]) throws -> (Int32, String) {
            let json = try JSONSerialization.data(withJSONObject: payload)
            let p = Process(); p.executableURL = script
            let input = Pipe(), error = Pipe(); p.standardInput = input; p.standardError = error
            p.standardOutput = FileHandle.nullDevice
            try p.run(); input.fileHandleForWriting.write(json); try input.fileHandleForWriting.close()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        for (command, _) in NoServeHookCases.cases {
            let (exit, stderr) = try run(["tool_name": "Bash", "tool_input": ["command": command, "description": "d"]])
            let refused = ServerCommandMatcher.refusal(command: command, runInBackground: false) != nil
            #expect((exit == 2) == refused, "\(command): script exit \(exit)")
            if exit == 2 { #expect(stderr.contains("recipe")) }
        }
        let background = try run(["tool_name": "Bash", "tool_input": ["command": "sleep 5", "run_in_background": true]])
        #expect(background.0 == 2)
    }
}
}
