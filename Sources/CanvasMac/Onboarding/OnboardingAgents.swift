import AppKit
import Base
import Foundation
import Runtime
import Work

/// Detection is each harness's own `executablePath()`, so onboarding and a dispatch agree. Sign-in opens Terminal: every login is interactive.
struct OnboardingAgent: Identifiable, Equatable, Sendable {
    let id: HarnessID
    let name: String
    let account: String
    let website: URL
    let installCommand: String
    let needsNode: Bool

    static let all: [OnboardingAgent] = [
        OnboardingAgent(id: .claude, name: "Claude Code", account: "Claude account",
                        website: URL(string: "https://docs.claude.com/en/docs/claude-code/setup")!,
                        installCommand: "curl -fsSL https://claude.ai/install.sh | bash", needsNode: false),
        OnboardingAgent(id: .codex, name: "Codex", account: "ChatGPT account",
                        website: URL(string: "https://developers.openai.com/codex/cli")!,
                        installCommand: "npm install -g @openai/codex", needsNode: true),
        OnboardingAgent(id: .opencode, name: "OpenCode", account: "Provider key",
                        website: URL(string: "https://opencode.ai")!,
                        installCommand: "curl -fsSL https://opencode.ai/install | bash", needsNode: false),
        OnboardingAgent(id: .pi, name: "Pi", account: "Provider key",
                        website: URL(string: "https://github.com/badlogic/pi-mono")!,
                        installCommand: "npm install -g @mariozechner/pi-coding-agent", needsNode: true),
    ]
}

enum AgentInstallState: Equatable, Sendable {
    case checking
    case missing
    case needsNode
    case installing
    case installed(path: String)
    case failed(String)

    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }
}

enum AgentAuthState: Equatable, Sendable {
    case unknown
    case checking
    case signedIn
    case signedOut
    case waiting
}

/// Runs off the main actor (`OffPool`), each command under a 10 s cap.
enum AgentProbe {
    static let statusTimeout: TimeInterval = 10

    static func executable(_ id: HarnessID) -> String? {
        HarnessRegistry.current.adapter(for: id)?.executablePath()
    }

    static func npmAvailable() -> Bool { LoginShellPath.find("npm") != nil }

    // MARK: - Installing

    /// Returns nil on success, else the last line worth showing.
    static func install(_ command: String, onLine: @escaping @Sendable (String) -> Void) -> String? {
        do {
            let output = try ProcessRunner.run(
                binary: loginShell, args: ["-l", "-c", command + " 2>&1"],
                idleTimeout: 300, readerGrace: 5, label: "onboarding-install",
                environmentOverrides: AgentEnvironment.overrides(),
                onStdoutLine: { onLine(clean($0)) })
            guard output.status != 0 else { return nil }
            let lines = String(decoding: output.stdout + output.stderr, as: UTF8.self)
                .split(separator: "\n").map { clean(String($0)) }.filter { !$0.isEmpty }
            return lines.last ?? "The installer stopped with exit code \(output.status)."
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - Signed in?

    /// `unknown`: the status command timed out or did not launch.
    enum SignIn: Equatable, Sendable {
        case signedIn
        case signedOut
        case unknown
    }

    /// Anything unreadable counts as signed out.
    static func isSignedIn(_ id: HarnessID, binary: String) -> Bool {
        signIn(id, binary: binary) == .signedIn
    }

    static func signIn(_ id: HarnessID, binary: String) -> SignIn {
        switch id {
        case .claude:
            // `claude auth status` prints JSON with `loggedIn`.
            guard let out = run(binary, ["auth", "status"]) else { return .unknown }
            guard let start = out.text.firstIndex(of: "{"),
                  let data = String(out.text[start...]).data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return .signedOut }
            return json["loggedIn"] as? Bool ?? false ? .signedIn : .signedOut
        case .codex:
            // Exit 0 and "Logged in using ChatGPT" (or an API key).
            guard let out = run(binary, ["login", "status"]) else { return .unknown }
            return out.status == 0 && out.text.localizedCaseInsensitiveContains("logged in")
                && !out.text.localizedCaseInsensitiveContains("not logged in") ? .signedIn : .signedOut
        case .opencode:
            // Ends "N credentials", and lists environment keys as "N environment variables".
            guard let out = run(binary, ["auth", "list"]) else { return .unknown }
            return count(in: out.text, before: "credential") + count(in: out.text, before: "environment variable") > 0
                ? .signedIn : .signedOut
        case .pi:
            return piSignIn(binary: binary)
        default:
            return .signedOut
        }
    }

    /// Retries only while the status command gives no answer.
    static func signIn(_ id: HarnessID, binary: String, attempts: Int, pause: TimeInterval) async -> SignIn {
        var answer = SignIn.unknown
        for attempt in 1...max(1, attempts) {
            answer = await Task.detached(priority: .utility) { signIn(id, binary: binary) }.value
            guard answer == .unknown else { return answer }
            Trace.line("agent probe: \(id.rawValue) sign-in status gave no answer, attempt \(attempt) of \(attempts)")
            if attempt < attempts { try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
        }
        return answer
    }

    /// `pi auth check` needs a provider: the default from Pi's settings first, then every provider in its auth file.
    private static func piSignIn(binary: String) -> SignIn {
        let environment = ProcessInfo.processInfo.environment
        let directory = environment["PI_CODING_AGENT_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pi/agent")
        func object(_ name: String) -> [String: Any]? {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        var providers: [String] = []
        if let preferred = object("settings.json")?["defaultProvider"] as? String { providers.append(preferred) }
        providers += (object("auth.json")?.keys.sorted() ?? []).filter { !providers.contains($0) }
        var answered = false
        for provider in providers.prefix(4) {
            guard let out = run(binary, ["auth", "check", "--provider", provider, "--json", "--no-refresh"])
            else { continue }
            answered = true
            guard let start = out.text.firstIndex(of: "{"),
                  let data = String(out.text[start...]).data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if json["status"] as? String == "ready" { return .signedIn }
        }
        return answered || providers.isEmpty ? .signedOut : .unknown
    }

    // MARK: - Signing in

    static func loginArguments(_ id: HarnessID) -> [String] {
        switch id {
        case .claude: return ["auth", "login"]
        case .codex: return ["login"]
        case .opencode: return ["auth", "login"]
        default: return []
        }
    }

    /// Does nothing when Claude Code is not installed.
    static func openClaudeLogin() {
        guard let agent = OnboardingAgent.all.first(where: { $0.id == .claude }),
              let binary = executable(.claude) else {
            Trace.line("claude sign-in: no claude binary found")
            return
        }
        do { try openLogin(for: agent, binary: binary) } catch {
            Trace.line("claude sign-in: could not open Terminal: \(error)")
        }
    }

    static func openLogin(for agent: OnboardingAgent, binary: String) throws {
        let quoted = "'" + binary.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let path = AgentEnvironment.overrides()["PATH"] ?? LoginShellPath.pathValue
        let lead: String
        if agent.id == .pi {
            lead = "echo 'Pi opens next. Type /login, choose a provider and finish in your browser.'\n"
                + "echo 'Then quit Pi with Ctrl+C twice and go back to Bicycle.'\necho\n"
        } else {
            lead = "echo 'Signing in to \(agent.name) for Bicycle.'\necho\n"
        }
        let command = ([quoted] + loginArguments(agent.id)).joined(separator: " ")
        let script = """
        #!/bin/zsh
        export PATH='\(path.replacingOccurrences(of: "'", with: "'\\''"))'
        cd "$HOME"
        clear
        \(lead)\(command)
        echo
        echo 'You can close this window and go back to Bicycle.'

        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-sign-in-\(agent.id.rawValue).command")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        NSWorkspace.shared.open([url], withApplicationAt: MacTerminal.app, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - Helpers

    private struct Result {
        let status: Int32
        let text: String
    }

    private static func run(_ binary: String, _ args: [String]) -> Result? {
        guard let output = try? ProcessRunner.run(
            binary: binary, args: args, idleTimeout: statusTimeout, readerGrace: 2,
            label: "onboarding-auth-status", environmentOverrides: AgentEnvironment.overrides())
        else { return nil }
        let text = clean(String(decoding: output.stdout, as: UTF8.self) + "\n"
                         + String(decoding: output.stderr, as: UTF8.self))
        return Result(status: output.status, text: text)
    }

    private static func count(in text: String, before noun: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: "(\\d+)\\s+" + noun) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) }
        }.reduce(0, +)
    }

    static func clean(_ line: String) -> String {
        let noEscapes = line.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "",
                                                  options: .regularExpression)
        let lastFrame = noEscapes.split(separator: "\r").last.map(String.init) ?? noEscapes
        return lastFrame.trimmingCharacters(in: .whitespaces)
    }

    private static var loginShell: String {
        let recorded = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
        return [recorded, ProcessInfo.processInfo.environment["SHELL"]].compactMap { $0 }
            .first { !$0.isEmpty } ?? "/bin/zsh"
    }
}
