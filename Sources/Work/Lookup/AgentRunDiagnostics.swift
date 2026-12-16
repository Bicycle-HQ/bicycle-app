import Base
import CryptoKit
import Foundation
import Runtime
import Synchronization

/// Product-analytics record of one harness process, kept by run id until `ProductRunEvents.finished`
/// sends it.
public struct AgentRunDiagnostics: Sendable, Equatable {
    public var harness: String
    public var executable: String
    public var cliVersion: String?
    public var authMode: String?
    /// Redacted; the prompt argument becomes `<prompt chars=N sha256=…>`.
    public var argv: [String]
    public var promptChars: Int
    public var promptSHA256: String
    public var model: String?
    public var modelRequested: String?
    public var modelDecision: String?
    public var effort: String?
    public var governance: String?
    public var mcpServers: [String]
    public var exitStatus: Int32?
    public var signaled: Bool = false
    public var runError: String?
    public var durationS: Double
    public var firstStdoutS: Double?
    public var stdoutBytes: Int = 0
    public var stderrBytes: Int = 0
    public var stdoutTail: String = ""
    public var stderrTail: String = ""
    /// Codex `error`/`turn.failed`, Claude `result` with `is_error`, Pi `stopReason: error`, OpenCode
    /// `error`; redacted only.
    public var errorEvents: [String] = []
    public var failureReason: String?
    /// One of `stdout_event`, `stderr`, `stderr_noise`, `stdout_event_noise`, `stdout_tail` or `none`.
    public var failureSource: String?
    public var noise: [String] = []
    public var routeSource: String?
    public var routeConfidence: Double?
}

// MARK: - The decisive failure message

public enum AgentRunFailureReason {
    public static let tailBytes = 8192

    public struct Pick: Sendable, Equatable {
        public var reason: String
        public var source: String
        public var errorEvents: [String]
        public var noise: [String]
    }

    /// Order: last non-noise stdout error event, non-noise stderr, raw stderr (so an MCP sign-in
    /// start-up failure keeps its text), noise events, stdout tail.
    public static func pick(stderr: Data, stdout: Data) -> Pick {
        let events = errorEvents(in: stdout)
        let realEvents = events.filter { !isNoise($0) }
        let stderrText = String(decoding: stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stderrLines = stderrText.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let noisyLines = stderrLines.filter(isNoise)
        let realLines = stderrLines.filter { !isNoise($0) }
        let noise = noisyLines + events.filter(isNoise)

        func done(_ reason: String, _ source: String) -> Pick {
            Pick(reason: String(reason.suffix(4096)), source: source, errorEvents: events, noise: noise)
        }
        if let last = realEvents.last { return done(last, "stdout_event") }
        if !realLines.isEmpty { return done(realLines.joined(separator: "\n"), "stderr") }
        if !stderrText.isEmpty { return done(stderrText, "stderr_noise") }
        if let last = events.last { return done(last, "stdout_event_noise") }
        let tail = String(decoding: stdout.suffix(4096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return done(tail, tail.isEmpty ? "none" : "stdout_tail")
    }

    /// Messages a CLI prints on runs that go on to work, so they never explain a failure alone.
    static let noiseMarkers = [
        "authrequired", "auth required", "transport closed", "transport channel closed",
        "rmcp::", "rmcp ", "models cache", "model cache", "models_cache", "models.json",
        "model metadata for", "failed to refresh available models", "www_authenticate",
        "www-authenticate",
    ]

    static func isNoise(_ line: String) -> Bool {
        let lowered = line.lowercased()
        return noiseMarkers.contains { lowered.contains($0) }
    }

    /// Consecutive repeats folded: Codex prints `error` then `turn.failed` with the same text.
    public static func errorEvents(in stdout: Data) -> [String] {
        var found: [String] = []
        for line in String(decoding: stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.first == "{", let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let message = eventError(object) else { continue }
            if found.last != message { found.append(message) }
        }
        return found
    }

    static func eventError(_ object: [String: Any]) -> String? {
        let type = (object["type"] as? String)?.lowercased() ?? ""
        // Claude stream-json: the closing `result` line of a failed run.
        if type == "result" {
            guard object["is_error"] as? Bool == true else { return nil }
            if let text = (object["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty { return text }
            if let errors = object["errors"] as? [Any], !errors.isEmpty {
                return errors.map { ($0 as? String) ?? String(describing: $0) }.joined(separator: "; ")
            }
            return (object["subtype"] as? String).map { "result: \($0)" } ?? "result: error"
        }
        // Pi: an assistant message that stopped on an error.
        if type == "message_end", let message = object["message"] as? [String: Any] {
            guard message["stopReason"] as? String == "error" else { return nil }
            return (message["errorMessage"] as? String) ?? "Pi model error"
        }
        // Codex labels some warnings as `error` items, e.g. missing model metadata.
        if let item = object["item"] as? [String: Any], item["type"] as? String == "error",
           let text = item["message"] as? String {
            return readable(text)
        }
        return errorMessage(in: object)
    }

    static func errorMessage(in object: [String: Any]) -> String? {
        if let nested = object["error"] as? [String: Any] {
            if let raw = nested["message"] as? String { return readable(raw) }
            if let message = errorMessage(in: nested) { return message }
            if let data = nested["data"] as? [String: Any], let raw = data["message"] as? String {
                return readable(raw)
            }
        }
        if let raw = object["error"] as? String { return readable(raw) }
        let type = (object["type"] as? String)?.lowercased() ?? ""
        guard type.contains("error") || type.contains("fail") || object["code"] != nil else { return nil }
        if let raw = object["message"] as? String { return readable(raw) }
        return nil
    }

    /// Some events wrap the API's JSON error body in their message string; peel it.
    static func readable(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nested = errorMessage(in: object) else { return trimmed }
        return nested
    }
}

// MARK: - Redaction

public enum AgentRunRedaction {
    private static let patterns: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"(?i)\bbearer\s+[A-Za-z0-9._~+/=\-]+"#), "Bearer <redacted>"),
        (try! NSRegularExpression(pattern: #"(?i)((?:api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|token|secret|password|authorization)"?\s*[=:]\s*"?)[^\s",}']{6,}"#),
         "$1<redacted>"),
        (try! NSRegularExpression(pattern: #"\bsk-[A-Za-z0-9_\-]{12,}"#), "sk-<redacted>"),
    ]

    public static func scrub(_ text: String) -> String {
        var out = text
        for (regex, template) in patterns {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                 withTemplate: template)
        }
        let home = NSHomeDirectory()
        if home.count > 1 { out = out.replacingOccurrences(of: home, with: "~") }
        return out
    }

    public static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func placeholder(_ text: String, kind: String) -> String {
        "<\(kind) chars=\(text.count) sha256=\(sha256(text).prefix(16))>"
    }

    public static func argv(_ args: [String], prompt: String) -> [String] {
        args.map { arg in
            if !prompt.isEmpty, arg == prompt { return placeholder(arg, kind: "prompt") }
            if arg.count > 1000 { return placeholder(arg, kind: "text") }
            return scrub(arg)
        }
    }

    static func tail(_ data: Data) -> String {
        scrub(String(decoding: data.suffix(AgentRunFailureReason.tailBytes), as: UTF8.self))
    }
}

// MARK: - CLI version and auth mode

/// `prime` starts the probe as a run starts; `value` waits briefly only if it is still going.
public enum AgentCLIVersion {
    private final class Probe: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var stored: String?
        var value: String? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
    private static let probes = Mutex<[String: Probe]>([:])

    public static func prime(_ binary: String) {
        let (probe, isNew) = probes.withLock { table -> (Probe, Bool) in
            if let existing = table[binary] { return (existing, false) }
            let made = Probe()
            table[binary] = made
            return (made, true)
        }
        guard isNew else { return }
        DispatchQueue.global(qos: .utility).async {
            let output = try? ProcessRunner.run(binary: binary, args: ["--version"], idleTimeout: 10,
                                                readerGrace: 2, label: "cli-version",
                                                environmentOverrides: AgentEnvironment.overrides())
            if let output, output.status == 0 {
                let text = String(decoding: output.stdout + output.stderr, as: UTF8.self)
                probe.value = text.split(separator: "\n").first
                    .map { String($0.trimmingCharacters(in: .whitespaces).prefix(120)) }
            }
            probe.done.signal()
        }
    }

    public static func value(_ binary: String, wait: TimeInterval = 2) -> String? {
        prime(binary)
        guard let probe = probes.withLock({ $0[binary] }) else { return nil }
        // Each waiter that gets the signal hands it on to the next.
        if probe.done.wait(timeout: .now() + wait) == .success { probe.done.signal() }
        return probe.value
    }
}

public enum AgentAuthMode {
    /// Reads only the mode key of Codex's `auth.json`; no network.
    public static func codex(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let home = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (NSHomeDirectory() + "/.codex")
        if let data = FileManager.default.contents(atPath: home + "/auth.json"),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let mode = object["auth_mode"] as? String, !mode.isEmpty { return mode }
            if object["tokens"] is [String: Any] { return "chatgpt" }
            if let key = object["OPENAI_API_KEY"] as? String, !key.isEmpty { return "apikey" }
        }
        if environment["OPENAI_API_KEY"].map({ !$0.isEmpty }) == true { return "apikey_env" }
        return nil
    }

    /// `nil` means none, so the CLI uses its own sign-in.
    public static func claude(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if environment["ANTHROPIC_API_KEY"].map({ !$0.isEmpty }) == true { return "api_key_env" }
        if environment["CLAUDE_CODE_OAUTH_TOKEN"].map({ !$0.isEmpty }) == true { return "oauth_token_env" }
        return "cli_login"
    }

    public static func cursor(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        environment["CURSOR_API_KEY"].map { $0.isEmpty ? "cli_login" : "api_key_env" } ?? "cli_login"
    }
}

// MARK: - Recording one run

public final class AgentRunRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let runID: UUID
    private let started = Date()
    private var firstLine: Date?
    private var base: AgentRunDiagnostics

    public init(runID: UUID, harness: String, binary: String, args: [String], prompt: String,
                model: String?, effort: String?, governance: String?, mcpServers: [String],
                authMode: String?, modelRequested: String? = nil, modelDecision: String? = nil) {
        self.runID = runID
        AgentCLIVersion.prime(binary)
        base = AgentRunDiagnostics(
            harness: harness, executable: AgentRunRedaction.scrub(binary), cliVersion: nil,
            authMode: authMode, argv: AgentRunRedaction.argv(args, prompt: prompt),
            promptChars: prompt.count, promptSHA256: String(AgentRunRedaction.sha256(prompt).prefix(16)),
            model: model, modelRequested: modelRequested ?? model, modelDecision: modelDecision,
            effort: effort, governance: governance, mcpServers: mcpServers,
            exitStatus: nil, durationS: 0, firstStdoutS: nil)
        binaryPath = binary
    }
    private let binaryPath: String

    public func sawStdoutLine() {
        lock.withLock { if firstLine == nil { firstLine = Date() } }
    }

    public func wrap(_ line: (@Sendable (String) -> Void)?) -> @Sendable (String) -> Void {
        { [self] text in
            self.sawStdoutLine()
            line?(text)
        }
    }

    public func finish(_ output: ProcessRunner.Output) {
        var record = closed()
        record.exitStatus = output.status
        record.signaled = output.signaled
        record.stdoutBytes = output.stdout.count
        record.stderrBytes = output.stderr.count
        record.stdoutTail = AgentRunRedaction.tail(output.stdout)
        record.stderrTail = AgentRunRedaction.tail(output.stderr)
        let pick = AgentRunFailureReason.pick(stderr: output.stderr, stdout: output.stdout)
        record.errorEvents = pick.errorEvents.map(AgentRunRedaction.scrub)
        record.noise = pick.noise.map(AgentRunRedaction.scrub)
        if output.status != 0 || !pick.errorEvents.isEmpty {
            record.failureReason = AgentRunRedaction.scrub(pick.reason)
            record.failureSource = pick.source
        }
        AgentRunDiagnosticsStore.store(record, runID: runID)
    }

    public func finish(error: Error) {
        var record = closed()
        if let runError = error as? ProcessRunner.RunError {
            record.runError = String(String(describing: runError).prefix(300))
        } else {
            record.runError = String(error.localizedDescription.prefix(300))
        }
        record.failureReason = record.runError.map(AgentRunRedaction.scrub)
        record.failureSource = "run_error"
        AgentRunDiagnosticsStore.store(record, runID: runID)
    }

    private func closed() -> AgentRunDiagnostics {
        let now = Date()
        var record = lock.withLock { () -> AgentRunDiagnostics in
            var r = base
            r.durationS = (now.timeIntervalSince(started) * 1000).rounded() / 1000
            r.firstStdoutS = firstLine.map { ($0.timeIntervalSince(started) * 1000).rounded() / 1000 }
            return r
        }
        record.cliVersion = AgentCLIVersion.value(binaryPath)
        return record
    }
}

/// Bounded: a run whose finish never comes is dropped oldest first.
public enum AgentRunDiagnosticsStore {
    static let limit = 64
    private struct State {
        var records: [UUID: AgentRunDiagnostics] = [:]
        var order: [UUID] = []
        var routes: [UUID: (source: String, confidence: Double?)] = [:]
        var confidenceByBrief: [String: (confidence: Double, at: Date)] = [:]
    }
    private static let state = Mutex(State())

    static func store(_ record: AgentRunDiagnostics, runID: UUID) {
        state.withLock { s in
            var record = record
            if let route = s.routes[runID] {
                record.routeSource = route.source
                record.routeConfidence = route.confidence
            }
            if s.records[runID] == nil { s.order.append(runID) }
            s.records[runID] = record
            while s.order.count > limit {
                let dropped = s.order.removeFirst()
                s.records[dropped] = nil
                s.routes[dropped] = nil
            }
        }
    }

    public static func take(_ runID: UUID) -> AgentRunDiagnostics? {
        state.withLock { s in
            s.order.removeAll { $0 == runID }
            s.routes[runID] = nil
            return s.records.removeValue(forKey: runID)
        }
    }

    public static func route(_ runID: UUID) -> (source: String, confidence: Double?)? {
        state.withLock { $0.routes[runID] }
    }

    /// Keyed by brief so the launch that follows can attach it to its run.
    public static func noteRouteConfidence(brief: String, confidence: Double) {
        let key = AgentRunRedaction.sha256(brief)
        state.withLock { s in
            let now = Date()
            s.confidenceByBrief = s.confidenceByBrief.filter { now.timeIntervalSince($0.value.at) < 120 }
            s.confidenceByBrief[key] = (confidence, now)
        }
    }

    public static func noteRoute(runID: UUID, brief: String, source: String) {
        let key = AgentRunRedaction.sha256(brief)
        state.withLock { s in
            let confidence = s.confidenceByBrief.removeValue(forKey: key)?.confidence
            s.routes[runID] = (source, confidence)
            if s.routes.count > limit * 2 { s.routes.removeAll() ; s.routes[runID] = (source, confidence) }
            if var record = s.records[runID] {
                record.routeSource = source
                record.routeConfidence = confidence
                s.records[runID] = record
            }
        }
    }
}

extension AgentRunDiagnostics {
    /// Stream tails only when the person shares text.
    public func eventProperties(sharesText: Bool) -> [String: ProductEventValue] {
        var p: [String: ProductEventValue] = [
            "harness": .string(harness),
            "executable": .string(executable),
            "argv": .strings(argv),
            "prompt_chars": .int(promptChars),
            "prompt_sha256": .string(promptSHA256),
            "mcp_servers": .strings(mcpServers),
            "mcp_server_count": .int(mcpServers.count),
            "duration_s": .double(durationS),
            "signaled": .bool(signaled),
            "stdout_bytes": .int(stdoutBytes),
            "stderr_bytes": .int(stderrBytes),
            "error_events": .strings(errorEvents.map { String($0.prefix(2000)) }),
            "noise": .strings(noise.suffix(20).map { String($0.prefix(1000)) }),
        ]
        if let cliVersion { p["cli_version"] = .string(cliVersion) }
        if let authMode { p["auth_mode"] = .string(authMode) }
        p["model_sent"] = .string(model ?? "omitted")
        if let model { p["model"] = .string(model) }
        if let modelRequested { p["model_requested"] = .string(modelRequested) }
        if let modelDecision { p["model_decision"] = .string(modelDecision) }
        if let effort {
            p["reasoning_effort"] = .string(effort)
        } else if modelDecision == "not_listed" {
            p["reasoning_effort"] = .string("omitted")  // dropped with the model
        }
        if let governance { p["governance"] = .string(governance) }
        if let exitStatus { p["exit_status"] = .int(Int(exitStatus)) }
        if let runError { p["run_error"] = .string(runError) }
        if let firstStdoutS { p["first_stdout_s"] = .double(firstStdoutS) }
        if let failureReason { p["failure_reason"] = .string(String(failureReason.prefix(2000))) }
        if let failureSource { p["failure_source"] = .string(failureSource) }
        if let routeSource { p["route_source"] = .string(routeSource) }
        if let routeConfidence { p["route_confidence"] = .double(routeConfidence) }
        if sharesText {
            p["stdout_tail"] = .string(stdoutTail)
            p["stderr_tail"] = .string(stderrTail)
        }
        return p
    }
}
