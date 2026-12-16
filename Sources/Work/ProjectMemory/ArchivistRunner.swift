import Base
import Runtime
import KnowledgeBase
import Foundation

public struct ArchivistRunRequest: Sendable, Equatable {
    public let harness: HarnessID
    public let model: String?
    /// The run's working directory, so its reads resolve.
    public let cwd: String
    /// Delivered on stdin.
    public let prompt: String
    public let schema: String
    /// Idle timeout; both CLIs print their answer only at the end, so this also caps the whole run.
    public let timeout: TimeInterval
    /// Not part of equality.
    public var cancellation: ProcessRunner.CancelToken?
    /// `nil` passes no flag.
    public let effort: String?
    /// Filled by the runner. Not part of equality.
    public var usage: ArchivistRunUsage?

    public init(harness: HarnessID, model: String?, cwd: String, prompt: String, schema: String,
                timeout: TimeInterval, cancellation: ProcessRunner.CancelToken? = nil, effort: String? = nil,
                usage: ArchivistRunUsage? = nil) {
        self.usage = usage
        self.harness = harness
        self.model = model
        self.cwd = cwd
        self.prompt = prompt
        self.schema = schema
        self.timeout = timeout
        self.cancellation = cancellation
        self.effort = effort
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.harness == rhs.harness && lhs.model == rhs.model && lhs.cwd == rhs.cwd && lhs.prompt == rhs.prompt
            && lhs.schema == rhs.schema && lhs.timeout == rhs.timeout
            && lhs.effort == rhs.effort
    }
}

/// The session ID lets the run be found in `~/.claude/projects`. Both stay nil without a result line.
public final class ArchivistRunUsage: @unchecked Sendable {
    public struct Tokens: Sendable, Equatable {
        public var input: Int
        public var output: Int
        public var cacheRead: Int
        public var cacheCreation: Int
    }

    private let lock = NSLock()
    private var storedTokens: Tokens?
    private var storedSessionID: String?

    public init() {}

    public var tokens: Tokens? { lock.lock(); defer { lock.unlock() }; return storedTokens }
    public var sessionID: String? { lock.lock(); defer { lock.unlock() }; return storedSessionID }

    public func record(tokens: Tokens?, sessionID: String?) {
        lock.lock(); storedTokens = tokens; storedSessionID = sessionID; lock.unlock()
    }

    public func record(envelope: [String: Any]) {
        let usage = envelope["usage"] as? [String: Any]
        let tokens = usage.map { u in
            Tokens(input: u["input_tokens"] as? Int ?? 0, output: u["output_tokens"] as? Int ?? 0,
                   cacheRead: u["cache_read_input_tokens"] as? Int ?? 0,
                   cacheCreation: u["cache_creation_input_tokens"] as? Int ?? 0)
        }
        record(tokens: tokens, sessionID: envelope["session_id"] as? String)
    }
}

public enum ArchivistRunError: Error, LocalizedError, Equatable {
    case binaryNotFound(String)
    case launchFailed(String)
    case timedOut(seconds: Double)
    case failed(status: Int32, detail: String)
    case unreadable(String)
    /// The detail is the CLI's own message, which names when the limit resets.
    case planLimit(String)

    public var errorDescription: String? {
        switch self {
        case let .binaryNotFound(harness): "no \(harness) CLI is installed"
        case let .launchFailed(detail): "the agent could not start: \(detail)"
        case let .timedOut(seconds): "the agent said nothing for \(Int(seconds))s and was stopped"
        case let .failed(status, detail): "the agent exited \(status): \(detail)"
        case let .unreadable(detail): "the agent's answer could not be read: \(detail)"
        case let .planLimit(detail): "the agent plan's usage limit was reached: \(detail)"
        }
    }
}

/// Blocking; the archivist calls it from a detached utility task. Success is the answer's JSON text.
public typealias ArchivistRunning = @Sendable (ArchivistRunRequest) -> Result<String, ArchivistRunError>

/// Claude runs with `--safe-mode`, read-only tools and `dontAsk`, so anything not allowed is refused.
/// Codex runs in the `read-only` sandbox.
public enum ArchivistAgentCLI {
    public static let label = "archivist"

    static let allowedClaudeTools = [
        "Read", "Grep", "Glob", "Bash(git log:*)", "Bash(git show:*)", "Bash(git diff:*)",
        "Bash(git blame:*)", "Bash(git status:*)", "Bash(git ls-files:*)", "Bash(ls:*)",
    ]

    public static func run(_ request: ArchivistRunRequest) -> Result<String, ArchivistRunError> {
        switch request.harness {
        case .codex: runCodex(request)
        case .cursor, .opencode, .pi: KnowledgeBaseRunner.runArchivist(request)
        default: runClaude(request)
        }
    }

    public static func claudeArguments(_ request: ArchivistRunRequest) -> [String] {
        var args = ["-p"]
        if let model = request.model { args += ["--model", model] }
        if let effort = request.effort { args += ["--effort", effort] }
        args += [
            "--json-schema", request.schema,
            "--output-format", "json",
            "--safe-mode",
            "--tools", "Read,Grep,Glob,Bash",
            "--allowedTools", allowedClaudeTools.joined(separator: ","),
            "--permission-mode", "dontAsk",
        ]
        // Read, Grep and Glob stay out of the person's private folders.
        if let settings = PrivacyGuard.claudeSettingsJSON(label: label) { args += ["--settings", settings] }
        return args
    }

    public static func codexArguments(_ request: ArchivistRunRequest, schemaPath: String, outputPath: String) -> [String] {
        var args = ["exec", "-C", request.cwd, "--skip-git-repo-check", "-s", "read-only",
                    "--output-schema", schemaPath, "-o", outputPath]
        if let model = request.model { args += ["-m", model] }
        if let effort = request.effort { args += ["-c", "model_reasoning_effort=\"\(effort)\""] }
        args.append("-")
        return args
    }

    private static func runClaude(_ request: ArchivistRunRequest) -> Result<String, ArchivistRunError> {
        guard let binary = SessionDiscovery.candidateBinaries.first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else { return .failure(.binaryNotFound("claude")) }
        return runClaude(request, binary: binary)
    }

    static func isPlanLimit(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("hit your session limit") || t.contains("usage limit reached") || t.contains("limit will reset")
    }

    /// The CLI sometimes prints its result and never exits (42 s of work held a slot for 15 minutes),
    /// so the result line ends the run.
    final class ResultLine: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var envelope: [String: Any]?

        func started(_ p: Process) { lock.lock(); process = p; lock.unlock() }

        func line(_ text: String) {
            guard text.hasPrefix("{"), let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "result" else { return }
            lock.lock(); envelope = object; let p = process; lock.unlock()
            p?.terminate()
        }

        var seen: [String: Any]? { lock.lock(); defer { lock.unlock() }; return envelope }
    }

    static func answer(from envelope: [String: Any]) -> Result<String, ArchivistRunError> {
        if envelope["is_error"] as? Bool == true {
            let text = (envelope["result"] as? String) ?? "the agent reported an error"
            return .failure(isPlanLimit(text) ? .planLimit(text) : .failed(status: 1, detail: text))
        }
        if let structured = envelope["structured_output"], JSONSerialization.isValidJSONObject(structured),
           let data = try? JSONSerialization.data(withJSONObject: structured) {
            return .success(String(decoding: data, as: UTF8.self))
        }
        if let result = envelope["result"] as? String { return .success(result) }
        return .failure(.unreadable("no structured_output or result in the envelope"))
    }

    /// A captured envelope decides the outcome whatever the stopped process's exit status was.
    static func runClaude(_ request: ArchivistRunRequest, binary: String) -> Result<String, ArchivistRunError> {
        let resultLine = ResultLine()
        let launched = launch(binary: binary, args: claudeArguments(request), request: request,
                              onStdoutLine: { resultLine.line($0) }, onStarted: { resultLine.started($0) })
        if let envelope = resultLine.seen {
            if let cost = envelope["total_cost_usd"] as? Double {
                Trace.line(String(format: "archivist cost $%.4f", cost))
            }
            request.usage?.record(envelope: envelope)
            return answer(from: envelope)
        }
        let output: ProcessRunner.Output
        switch launched {
        case let .success(value): output = value
        case let .failure(error): return .failure(error)
        }
        let stdout = String(decoding: output.stdout, as: UTF8.self)
        if output.status != 0 {
            let stderr = String(decoding: output.stderr, as: UTF8.self)
            if isPlanLimit(stdout) || isPlanLimit(stderr) {
                return .failure(.planLimit(stdout.isEmpty ? String(stderr.suffix(300)) : String(stdout.suffix(300))))
            }
            let failure = ClaudeCLIFailure.describe(stdout: output.stdout, stderr: output.stderr, status: output.status)
            return .failure(.failed(status: output.status, detail: failure.reason))
        }
        guard let envelope = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any] else {
            return .failure(.unreadable(String(stdout.prefix(200))))
        }
        request.usage?.record(envelope: envelope)
        return answer(from: envelope)
    }

    private static func runCodex(_ request: ArchivistRunRequest) -> Result<String, ArchivistRunError> {
        guard let binary = CodexRunner.Options().resolvedBinary() else { return .failure(.binaryNotFound("codex")) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-archivist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schemaPath = directory.appendingPathComponent("schema.json").path
        let outputPath = directory.appendingPathComponent("answer.json").path
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try request.schema.write(toFile: schemaPath, atomically: true, encoding: .utf8)
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }
        let output: ProcessRunner.Output
        switch launch(binary: binary, args: codexArguments(request, schemaPath: schemaPath, outputPath: outputPath),
                      request: request) {
        case let .success(value): output = value
        case let .failure(error): return .failure(error)
        }
        guard output.status == 0 else {
            let detail = String(decoding: output.stderr.suffix(400), as: UTF8.self)
            return .failure(.failed(status: output.status, detail: detail))
        }
        guard let answer = try? String(contentsOfFile: outputPath, encoding: .utf8), !answer.isEmpty else {
            return .failure(.unreadable("codex wrote no answer file"))
        }
        return .success(answer)
    }

    private static func launch(binary: String, args: [String], request: ArchivistRunRequest,
                               onStdoutLine: (@Sendable (String) -> Void)? = nil,
                               onStarted: (@Sendable (Process) -> Void)? = nil) -> Result<ProcessRunner.Output, ArchivistRunError> {
        do {
            return .success(try ProcessRunner.run(
                binary: binary, args: args, idleTimeout: request.timeout, readerGrace: 15, label: label,
                // Codex has no hook, so its brief asks it (`PrivacyGuard`).
                input: .data(Data((request.harness == .codex
                    ? request.prompt + "\n\n" + PrivacyGuard.codexSentence : request.prompt).utf8)),
                currentDirectory: URL(fileURLWithPath: request.cwd, isDirectory: true),
                cancellation: request.cancellation,
                onStdoutLine: onStdoutLine, onStarted: onStarted))
        } catch let error as ProcessRunner.RunError {
            switch error {
            case let .idle(seconds), let .toolStalled(_, seconds):
                return .failure(.timedOut(seconds: seconds))
            default:
                return .failure(.launchFailed(error.localizedDescription))
            }
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }
    }
}
