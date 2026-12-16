import Base
import Runtime
import KnowledgeBase
import Foundation

/// Every mode passes `--trust`: a headless run in an untrusted folder stops at the trust prompt. Write modes add `--force`.
/// Canvas does not pass `--api-key`; the child inherits `CURSOR_API_KEY` or the CLI login.
public enum CursorRunner {

    public struct Options: Sendable {
        public var model: String?
        public var governance: String?
        public var idleTimeout: TimeInterval
        public var readerGrace: TimeInterval
        public var binaryOverride: String?
        public var candidateBinaries: [String]

        public init(
            model: String? = nil,
            governance: String? = nil,
            idleTimeout: TimeInterval = 300,
            readerGrace: TimeInterval = 15,
            binaryOverride: String? = nil,
            candidateBinaries: [String] = CursorRunner.defaultCandidateBinaries()
        ) {
            self.model = model
            self.governance = governance
            self.idleTimeout = idleTimeout
            self.readerGrace = readerGrace
            self.binaryOverride = binaryOverride
            self.candidateBinaries = candidateBinaries
        }

        public func resolvedBinary() -> String? {
            if let binaryOverride { return binaryOverride }
            return candidateBinaries.first { FileManager.default.isExecutableFile(atPath: $0) }
        }
    }

    public static func defaultCandidateBinaries() -> [String] {
        var paths: [String] = []
        let home = NSHomeDirectory()
        // Finder-launched apps often lack ~/.local/bin on PATH. `cursor-agent` outranks `agent`,
        // a generic name another tool can claim.
        for name in ["cursor-agent", "agent"] {
            let local = (home as NSString).appendingPathComponent(".local/bin/\(name)")
            if !paths.contains(local) { paths.append(local) }
            if let found = LoginShellPath.find(name), !paths.contains(found) { paths.append(found) }
            for directory in LoginShellPath.directories {
                let path = directory + "/" + name
                if !paths.contains(path) { paths.append(path) }
            }
        }
        return paths
    }

    static func arguments(for request: LookupRequest, options: Options) -> [String] {
        var args = ["-p", "--output-format", "stream-json"]
        if let resume = request.resumeID, !resume.isEmpty {
            args += ["--resume", resume]
        }
        if let model = options.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            args += ["--model", model]
        }
        args += governanceArguments(raw: options.governance)
        return args
    }

    /// A voice question must never gain `--force` and edit the project.
    public static let voiceGovernanceArguments: [String] = ["--trust"]

    /// Streams partial text so speech starts before the reply finishes.
    public static func voiceArguments(model: String, prompt: String) -> [String] {
        var args = ["-p", "--output-format", "stream-json", "--stream-partial-output"]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty { args += ["--model", trimmedModel] }
        args += voiceGovernanceArguments
        args.append(prompt)
        return args
    }

    public static func governanceArguments(raw: String?) -> [String] {
        guard let raw, let mode = CodexSandboxMode(rawValue: raw) else { return ["--trust"] }
        switch mode {
        case .inherit, .readOnly:
            return ["--trust"]
        case .workspaceWrite, .dangerFullAccess:
            return ["--trust", "--force"]
        }
    }

    static func roleStatement(for request: LookupRequest) -> String {
        request.resumeID == nil ? CodexRunner.coldRoleStatement : LookupRunner.roleStatement
    }

    static func prompt(for request: LookupRequest) -> String {
        """
        \(roleStatement(for: request))

        \(ConnectedMCPServers.rule(naming: ConnectedMCPServers.cursorNames(cwd: request.cwd)))

        Do what the brief asks — answer it if it is \
        a question, carry it out if it asks for something to be done, teach \
        it if it asks to understand something — and \
        report back, as JSON matching this schema: `detail` is the full \
        answer in plain text, naming files and symbols.

        \(LookupRunner.schema(for: request))

        \(LookupRunner.reportRules)

        \(LookupRunner.structuredFieldsRules)

        \(request.imageRulesBlock)\(request.slidesCapabilityBlock)\(request.researchWikiInstructions)

        \(request.briefBlock)
        """
    }

    static func lineReporter(
        _ onActivity: (@Sendable (String) -> Void)?,
        collector: Collector
    ) -> @Sendable (String) -> Void {
        { line in
            collector.accept(line)
            if let sentence = LookupActivity.describe(cursorLine: line) { onActivity?(sentence) }
        }
    }

    public static func run(
        _ request: LookupRequest,
        options: Options = Options(),
        cancellation: ProcessRunner.CancelToken? = nil,
        onActivity: (@Sendable (String) -> Void)? = nil,
        onRawEvent: (@Sendable (AgentStreamEvent) -> Void)? = nil
    ) -> Result<LookupAnswer, LookupFailure> {
        guard request.verb == .cursor else { return .failure(.wrongRunner(request.verb)) }
        guard let binary = options.resolvedBinary() else { return .failure(.binaryNotFound(.cursor)) }

        let collector = Collector(onRawEvent: onRawEvent)
        // The stream's `result` line is the answer; the process is ended once it is in. See
        // `ResultStop`.
        let stop = ResultStop(chainedTo: cancellation)
        defer { stop.finished() }
        let report = lineReporter(onActivity, collector: collector)
        let runID = request.runID
        let promptText = prompt(for: request)
        var args = arguments(for: request, options: options)
        args.append(promptText)

        let recorder = AgentRunRecorder(
            runID: request.runID, harness: HarnessID.cursor.rawValue, binary: binary, args: args,
            prompt: promptText, model: options.model, effort: nil, governance: nil,
            mcpServers: ConnectedMCPServers.cursorNames(cwd: request.cwd),
            authMode: AgentAuthMode.cursor())
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: binary,
                args: args,
                idleTimeout: options.idleTimeout,
                readerGrace: options.readerGrace,
                label: ProcessRunner.lookupLabel,
                input: .devNull,
                currentDirectory: URL(fileURLWithPath: request.cwd, isDirectory: true),
                cancellation: stop.token,
                onStdoutLine: { line in
                    recorder.sawStdoutLine()
                    report(line)
                    if collector.claimFinalResult() {
                        stop.stop(after: LookupRunner.resultGrace, runID: runID, source: "result")
                    }
                }
            )
            recorder.finish(output)
        } catch let error as ProcessRunner.RunError {
            recorder.finish(error: error)
            switch error {
            case .binaryNotFound: return .failure(.binaryNotFound(.cursor))
            case let .launchFailed(detail): return .failure(.launchFailed(detail))
            case let .idle(seconds): return .failure(.idle(seconds: seconds, partial: collector.partialText))
            case let .toolStalled(tool, seconds):
                return .failure(.toolStalled(tool: tool, seconds: seconds, partial: collector.partialText))
            case .incompleteOutput: return .failure(.incompleteOutput)
            case .incompleteInput: return .failure(.launchFailed("the prompt was not delivered"))
            case .cancelled:
                // Ended because its result was in, not by the caller: an answer.
                if !stop.personCancelled, collector.errorMessage == nil, let text = collector.resultText {
                    return ExternalHarnessRunner.parse(text: text, sessionID: collector.sessionID)
                }
                return .failure(.cancelled)
            }
        } catch {
            recorder.finish(error: error)
            return .failure(.launchFailed(error.localizedDescription))
        }

        if let error = collector.errorMessage {
            return .failure(.agentError(error))
        }
        // A child ended after its result exits on a signal; not a failure.
        if output.status != 0, !(stop.stoppedOnResult && collector.resultText != nil) {
            return .failure(commandFailure(status: output.status, stderr: output.stderr, stdout: output.stdout))
        }
        guard let resultText = collector.resultText else {
            return .failure(.envelopeUnparseable("no result line in cursor stream"))
        }
        return ExternalHarnessRunner.parse(text: resultText, sessionID: collector.sessionID)
    }

    static func commandFailure(status: Int32, stderr: Data, stdout: Data) -> LookupFailure {
        // The stream's own error event wins over stderr noise.
        let diagnostic = AgentRunFailureReason.pick(stderr: stderr, stdout: stdout).reason
        let lowered = diagnostic.lowercased()
        if lowered.contains("not authenticated") || lowered.contains("authentication") {
            return .commandFailedExplained(
                status: status, stderr: diagnostic,
                reason: "Cursor is not signed in; run cursor-agent login or set CURSOR_API_KEY and try again")
        }
        return .commandFailed(status: status, stderr: diagnostic)
    }

    final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private let onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?
        private var storedSessionID: String?
        private var storedResult: String?
        private var storedError: String?
        private var storedPartial = ""
        private var finalClaimed = false
        /// The island wants one thought, not a row per token.
        private var thinking = ""

        init(onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?) {
            self.onRawEvent = onRawEvent
        }

        var sessionID: String? { lock.withLock { storedSessionID } }
        var resultText: String? { lock.withLock { storedResult } }
        var errorMessage: String? { lock.withLock { storedError } }

        func claimFinalResult() -> Bool {
            lock.withLock {
                guard storedResult != nil, storedError == nil, !finalClaimed else { return false }
                finalClaimed = true
                return true
            }
        }
        var partialText: String? {
            lock.withLock {
                let text = storedPartial.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            }
        }

        func accept(_ line: String) {
            let events = lock.withLock { ingest(line) }
            for event in events { onRawEvent?(event) }
        }

        private func ingest(_ line: String) -> [AgentStreamEvent] {
            guard let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { return [] }

            if let session = (event["session_id"] as? String) ?? (event["sessionId"] as? String) {
                storedSessionID = session
            }

            switch type {
            case "thinking":
                return ingestThinking(event)
            case "tool_call":
                return ingestTool(event)
            case "assistant":
                return ingestAssistant(event)
            case "result":
                ingestResult(event)
                // So the coordinator knows the run's result is in.
                return [AgentStreamEvent(kind: .result(isError: event["is_error"] as? Bool == true, costUSD: nil,
                                                       text: Self.clip(event["result"] as? String ?? "")))]
            default:
                return []
            }
        }

        private func ingestThinking(_ event: [String: Any]) -> [AgentStreamEvent] {
            let subtype = event["subtype"] as? String
            if subtype == "delta" {
                thinking += event["text"] as? String ?? ""
                return []
            }
            let text = thinking.trimmingCharacters(in: .whitespacesAndNewlines)
            thinking = ""
            guard subtype == "completed", !text.isEmpty else { return [] }
            return [AgentStreamEvent(kind: .thinking(text: Self.clip(text)))]
        }

        /// With `--stream-partial-output` the CLI also emits deltas (`timestamp_ms`) and a duplicate
        /// flush (`model_call_id`) that repeat the finished message.
        private func ingestAssistant(_ event: [String: Any]) -> [AgentStreamEvent] {
            if event["timestamp_ms"] != nil || event["model_call_id"] != nil { return [] }
            guard let message = event["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            let text = content.compactMap { block -> String? in
                guard block["type"] as? String == "text" else { return nil }
                return block["text"] as? String
            }.joined()
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            storedPartial = trimmed
            return [AgentStreamEvent(kind: .text(text: Self.clip(trimmed)))]
        }

        private func ingestResult(_ event: [String: Any]) {
            if event["is_error"] as? Bool == true {
                storedError = (event["result"] as? String) ?? "cursor agent error"
            } else if let result = event["result"] as? String {
                storedResult = result
            }
            if let session = (event["session_id"] as? String) ?? (event["sessionId"] as? String) {
                storedSessionID = session
            }
        }

        private func ingestTool(_ event: [String: Any]) -> [AgentStreamEvent] {
            guard let subtype = event["subtype"] as? String,
                  let toolCall = event["tool_call"] as? [String: Any],
                  let shaped = Self.claudeShaped(toolCall) else { return [] }
            let id = event["call_id"] as? String ?? ""
            if subtype == "started" {
                return [AgentStreamEvent(kind: .toolUse(
                    id: id, name: shaped.name, inputJSON: Self.json(shaped.input)))]
            }
            guard subtype == "completed" else { return [] }
            let outcome = Self.outcome(toolCall)
            return [AgentStreamEvent(kind: .toolResult(
                toolUseID: id, text: Self.clip(outcome.text), isError: outcome.isError))]
        }

        /// Cursor nests the call under `readToolCall`, `writeToolCall`, …; the working island reads
        /// Claude's tool names.
        static func claudeShaped(_ toolCall: [String: Any]) -> (name: String, input: [String: Any])? {
            guard let match = toolCall.first(where: { $0.key.hasSuffix("ToolCall") }),
                  let body = match.value as? [String: Any] else { return nil }
            let args = body["args"] as? [String: Any] ?? [:]
            switch match.key {
            case "readToolCall":
                return ("Read", pathInput(args))
            case "writeToolCall":
                return ("Write", pathInput(args))
            case "editToolCall", "strReplaceToolCall":
                return ("Edit", pathInput(args))
            case "deleteToolCall":
                return ("Delete", pathInput(args))
            case "shellToolCall", "bashToolCall", "execToolCall":
                return ("Bash", ["command": stringArg(args, keys: ["command", "cmd"])])
            case "grepToolCall":
                return ("Grep", ["pattern": stringArg(args, keys: ["pattern", "query"])])
            case "globToolCall", "lsToolCall":
                return ("Glob", ["pattern": stringArg(args, keys: ["glob_pattern", "pattern"])])
            default:
                let stem = match.key.dropLast("ToolCall".count)
                let name = stem.isEmpty ? "tool" : stem.prefix(1).uppercased() + stem.dropFirst()
                return (String(name), args)
            }
        }

        private static func pathInput(_ args: [String: Any]) -> [String: Any] {
            let path = stringArg(args, keys: ["path", "file_path"])
            return ["file_path": path, "path": path]
        }

        private static func stringArg(_ args: [String: Any], keys: [String]) -> String {
            for key in keys {
                if let value = args[key] as? String, !value.isEmpty { return value }
            }
            return ""
        }

        private static func outcome(_ toolCall: [String: Any]) -> (text: String, isError: Bool) {
            guard let match = toolCall.first(where: { $0.key.hasSuffix("ToolCall") }),
                  let body = match.value as? [String: Any],
                  let result = body["result"] as? [String: Any] else { return ("", false) }
            if let success = result["success"] as? [String: Any] {
                return (success["content"] as? String ?? "", false)
            }
            if let message = (result["error"] as? [String: Any])?["message"] as? String {
                return (message, true)
            }
            if let message = result["error"] as? String { return (message, true) }
            return ("", false)
        }

        /// Shortens string values, not the serialized JSON: a cut inside a string makes `parseInput`
        /// return nothing.
        private static func json(_ input: [String: Any]) -> String {
            let limited = clipStrings(input, maxUTF8: AgentStreamEvent.maxTextLength)
            guard JSONSerialization.isValidJSONObject(limited),
                  let data = try? JSONSerialization.data(withJSONObject: limited, options: [.sortedKeys])
            else { return "{}" }
            return String(decoding: data, as: UTF8.self)
        }

        private static func clipStrings(_ input: [String: Any], maxUTF8: Int) -> [String: Any] {
            var limit = maxUTF8
            var current = input
            for _ in 0..<8 {
                guard JSONSerialization.isValidJSONObject(current),
                      let data = try? JSONSerialization.data(withJSONObject: current, options: [.sortedKeys])
                else { return input }
                if data.count <= maxUTF8 { return current }
                limit = max(32, limit / 2)
                current = shorteningStrings(input, to: limit)
            }
            return shorteningStrings(input, to: 32)
        }

        private static func shorteningStrings(_ input: [String: Any], to limit: Int) -> [String: Any] {
            var copy: [String: Any] = [:]
            for (key, value) in input {
                if let string = value as? String, string.count > limit {
                    copy[key] = String(string.prefix(limit))
                } else if let nested = value as? [String: Any] {
                    copy[key] = shorteningStrings(nested, to: limit)
                } else {
                    copy[key] = value
                }
            }
            return copy
        }

        private static func clip(_ text: String) -> String {
            text.count > AgentStreamEvent.maxTextLength
                ? String(text.prefix(AgentStreamEvent.maxTextLength)) : text
        }
    }
}
