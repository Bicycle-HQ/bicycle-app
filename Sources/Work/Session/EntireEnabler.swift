import Base
import Foundation
import Runtime

/// Turns Entire on in a board's git folder unless already on; telemetry off, logs never pushed, hooks for
/// each installed harness. Runs off-main, once per folder per launch.
public enum EntireEnabler {
    static let harnesses: [(id: HarnessID, entireName: String)] = [
        (.claude, "claude-code"), (.codex, "codex"), (.opencode, "opencode"), (.pi, "pi"),
    ]

    static func installedAgents() -> [String] {
        harnesses.filter { HarnessRegistry.current.adapter(for: $0.id)?.executablePath() != nil }.map(\.entireName)
    }

    static let idleTimeout: TimeInterval = 30

    static let processLabel = "entire"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: Set<String> = []
    private static let queue = DispatchQueue(label: "app.usebicycle.entire-enable", qos: .utility)

    /// App only: a test process must not install hooks with whatever `entire` is on PATH.
    public static func ensure(folder: String) {
        guard !folder.isEmpty, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let key = URL(fileURLWithPath: folder).standardizedFileURL.path
        lock.lock()
        let first = seen.insert(key).inserted
        lock.unlock()
        guard first else { return }
        queue.async { run(folder: key) }
    }

    /// The bundled binary next to the app's executable, then PATH.
    static func binary() -> String? {
        var candidates: [String] = []
        if let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("entire") {
            candidates.append(bundled.path)
        }
        candidates += ["/opt/homebrew/bin/entire", "/usr/local/bin/entire"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Reads disk: `git rev-parse` prompts to install the developer tools.
    /// Walks strings: `URL("/").deletingLastPathComponent()` is `/..` and never stops.
    static func isInsideGitRepository(_ folder: String) -> Bool {
        var path = URL(fileURLWithPath: folder).standardizedFileURL.path
        while true {
            if FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".git")) { return true }
            let parent = (path as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == path { return false }
            path = parent
        }
    }

    private static func run(folder: String) {
        guard isInsideGitRepository(folder) else {
            Trace.line("entire: skipped, not a git repository \(folder)")
            return
        }
        guard let binary = binary() else {
            Trace.line("entire: failed, no entire binary \(folder)")
            return
        }
        guard let status = invoke(binary, ["status", "--json"], in: folder) else { return }
        if isEnabled(statusJSON: status.stdout) {
            Trace.line("entire: already enabled \(folder)")
            return
        }
        let agents = installedAgents()
        guard let first = agents.first else {
            Trace.line("entire: skipped, no harness installed \(folder)")
            return
        }
        let enable = ["enable", "--agent", first, "--local", "--telemetry=false", "--skip-push-sessions",
                      "--no-init-repo", "--absolute-git-hook-path"]
        guard let enabled = invoke(binary, enable, in: folder), check(enabled, "enable", folder) else { return }
        for agent in agents.dropFirst() {
            guard let added = invoke(binary, ["agent", "add", agent], in: folder),
                  check(added, "agent add \(agent)", folder) else { return }
        }
        Trace.line("entire: enabled \(folder) agents=\(agents.joined(separator: ","))")
    }

    static func isEnabled(statusJSON: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: statusJSON) as? [String: Any] else { return false }
        return object["enabled"] as? Bool == true
    }

    private static func invoke(_ binary: String, _ args: [String], in folder: String) -> ProcessRunner.Output? {
        do {
            return try ProcessRunner.run(binary: binary, args: args, idleTimeout: idleTimeout, readerGrace: 2,
                                         label: processLabel, input: .devNull,
                                         currentDirectory: URL(fileURLWithPath: folder),
                                         environmentOverrides: ["PATH": searchPath])
        } catch {
            Trace.line("entire: failed \(args.prefix(2).joined(separator: " ")) \(folder): \(error.localizedDescription)")
            return nil
        }
    }

    private static func check(_ output: ProcessRunner.Output, _ step: String, _ folder: String) -> Bool {
        guard output.status != 0 else { return true }
        // Some of Entire's errors go to stdout; that is read when stderr is empty.
        var message = String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if message.isEmpty {
            message = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        Trace.line("entire: failed \(step) \(folder) exit=\(output.status): \(message)")
        return false
    }

    /// An app opened from Finder gets a bare PATH; Entire calls `git`.
    private static var searchPath: String {
        let inherited = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return inherited + ":/opt/homebrew/bin:/usr/local/bin"
    }
}
