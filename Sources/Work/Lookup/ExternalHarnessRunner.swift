import Base
import Runtime
import KnowledgeBase
import Foundation

/// OpenCode and Pi: their JSON streams carry the answer rather than an output file. Custom agents share the
/// prompt, the failure mapping and the answer parser.
enum ExternalHarnessRunner {
    enum Kind: Equatable { case opencode, pi }

    static func executable(_ name: String) -> String? {
        LoginShellPath.find(name)
    }

    static func prompt(_ request: LookupRequest, kind: Kind) -> String {
        prompt(request, mcpServers: kind == .opencode
            ? ConnectedMCPServers.opencodeNames(cwd: request.cwd)
            : ConnectedMCPServers.piNames(cwd: request.cwd))
    }

    /// Also the prompt of every agent the person added.
    static func prompt(_ request: LookupRequest, mcpServers names: [String]) -> String {
        let servers = ConnectedMCPServers.rule(naming: names)
        return """
        \(LookupRunner.roleStatement)

        \(servers)

        Do the user's request. Return only a JSON object matching this schema, with a short `spoken` answer suitable for speech, a complete `detail` answer and every other required field:
        \(LookupRunner.schema(for: request))

        \(LookupRunner.reportRules)

        \(request.imageRulesBlock)\(request.slidesCapabilityBlock)\(request.researchWikiInstructions)

        \(request.briefBlock)
        """
    }

    /// Read-only runs use OpenCode's `plan` agent and only Pi's reading tools.
    public static let readOnlyGovernance = "read-only"
    static let piReadOnlyTools = "read,grep,find,ls"

    static func arguments(_ kind: Kind, request: LookupRequest,
                          settings: HarnessRunSettings) -> [String] {
        let model = settings.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = settings.effort?.trimmingCharacters(in: .whitespacesAndNewlines)
        let readOnly = settings.governance == readOnlyGovernance
        switch kind {
        case .opencode:
            var args = ["run", "--format", "json", "--dir", request.cwd]
            if let id = request.resumeID { args += ["--session", id] }
            if let model, !model.isEmpty, model != "default" { args += ["--model", model] }
            if let effort, !effort.isEmpty { args += ["--variant", effort] }
            if readOnly { args += ["--agent", "plan"] }
            args.append(prompt(request, kind: kind))
            return args
        case .pi:
            var args = ["--print", "--mode", "json", "--session-id", request.sessionID]
            if let model, !model.isEmpty, model != "default" { args += ["--model", model] }
            if let effort, !effort.isEmpty { args += ["--thinking", effort] }
            if readOnly { args += ["--tools", piReadOnlyTools] }
            args.append(prompt(request, kind: kind))
            return args
        }
    }

    static func run(_ kind: Kind, request: LookupRequest, settings: HarnessRunSettings,
                    binaryOverride: String? = nil,
                    cancellation: ProcessRunner.CancelToken?,
                    onActivity: (@Sendable (String) -> Void)?,
                    onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure> {
        let id: HarnessID = kind == .opencode ? .opencode : .pi
        let binary = binaryOverride ?? executable(id.rawValue)
        guard let binary, FileManager.default.isExecutableFile(atPath: binary) else {
            return .failure(.binaryNotFound(id))
        }
        let collector = Collector(kind: kind, onActivity: onActivity, onRawEvent: onRawEvent)
        let args = arguments(kind, request: request, settings: settings)
        let recorder = AgentRunRecorder(
            runID: request.runID, harness: id.rawValue, binary: binary, args: args,
            prompt: prompt(request, kind: kind), model: settings.model, effort: settings.effort,
            governance: settings.governance,
            mcpServers: kind == .opencode ? ConnectedMCPServers.opencodeNames(cwd: request.cwd)
                : ConnectedMCPServers.piNames(cwd: request.cwd),
            authMode: nil)
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(binary: binary,
                args: args,
                idleTimeout: 300, readerGrace: 15, label: ProcessRunner.lookupLabel,
                input: .devNull, currentDirectory: URL(fileURLWithPath: request.cwd, isDirectory: true),
                environmentOverrides: AgentEnvironment.overrides(),
                cancellation: cancellation, onStdoutLine: { recorder.sawStdoutLine(); collector.accept($0) })
            recorder.finish(output)
        } catch let error as ProcessRunner.RunError {
            recorder.finish(error: error)
            return .failure(failure(error, id: id, partial: collector.lastText))
        } catch {
            recorder.finish(error: error)
            return .failure(.launchFailed(error.localizedDescription))
        }

        if output.status != 0 {
            // The stream's own error event wins over stderr noise.
            let diagnostic = AgentRunFailureReason.pick(stderr: output.stderr, stdout: output.stdout).reason
            return .failure(.commandFailed(status: output.status, stderr: diagnostic))
        }
        if let error = collector.error { return .failure(.agentError(error)) }
        guard let text = collector.lastText else { return .failure(.envelopeUnparseable("no assistant text in JSON stream")) }
        return parse(text: text, sessionID: collector.sessionID ?? (kind == .pi ? request.sessionID : nil))
    }

    static func failure(_ error: ProcessRunner.RunError, id: HarnessID, partial: String?) -> LookupFailure {
        switch error {
        case .binaryNotFound: .binaryNotFound(id)
        case let .launchFailed(detail): .launchFailed(detail)
        case let .idle(seconds): .idle(seconds: seconds, partial: partial)
        case let .toolStalled(tool, seconds): .toolStalled(tool: tool, seconds: seconds, partial: partial)
        case .incompleteOutput: .incompleteOutput
        case .incompleteInput: .launchFailed("the prompt was not delivered")
        case .cancelled: .cancelled
        }
    }

    /// JSON is read bare, fenced, or between the first `{` and last `}`; prose with no JSON is still
    /// the answer, with empty report fields.
    static func parse(text: String, sessionID: String?) -> Result<LookupAnswer, LookupFailure> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var json = trimmed
        if trimmed.hasPrefix("```") {
            let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
            json = lines.dropFirst().dropLast().joined(separator: "\n")
        }
        var payload = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        if payload == nil, let open = trimmed.firstIndex(of: "{"), let close = trimmed.lastIndex(of: "}"),
           open < close {
            payload = try? JSONSerialization.jsonObject(with: Data(trimmed[open...close].utf8)) as? [String: Any]
        }
        if let payload {
            return LookupRunner.answer(from: payload, costUSD: nil, sessionID: sessionID)
        }
        let spoken = ReportBuilder.firstSentence(trimmed)
        guard !spoken.isEmpty else { return .failure(.envelopeUnparseable(String(trimmed.prefix(200)))) }
        return .success(LookupAnswer(spoken: spoken, detail: trimmed, sessionID: sessionID))
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private let kind: Kind
        private let onActivity: (@Sendable (String) -> Void)?
        private let onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?
        private var storedSessionID: String?
        private var storedText: String?
        private var storedError: String?
        var sessionID: String? { lock.withLock { storedSessionID } }
        var lastText: String? { lock.withLock { storedText } }
        var error: String? { lock.withLock { storedError } }

        init(kind: Kind, onActivity: (@Sendable (String) -> Void)?,
             onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?) {
            self.kind = kind
            self.onActivity = onActivity
            self.onRawEvent = onRawEvent
        }

        func accept(_ line: String) {
            guard let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { return }
            if let session = (event["sessionID"] as? String) ?? (event["sessionId"] as? String) {
                lock.withLock { storedSessionID = session }
            }
            switch kind {
            case .opencode:
                let part = event["part"] as? [String: Any] ?? [:]
                if type == "text", let text = part["text"] as? String {
                    lock.withLock { storedText = text }
                    onRawEvent?(AgentStreamEvent(kind: .text(text: String(text.prefix(4000)))))
                } else if type == "tool_use" {
                    let name = part["tool"] as? String ?? "tool"
                    onActivity?("Using \(name)")
                    onRawEvent?(AgentStreamEvent(kind: .toolUse(id: part["callID"] as? String ?? "",
                        name: name, inputJSON: "{}")))
                } else if type == "error" {
                    lock.withLock { storedError = String(describing: event["error"] ?? "OpenCode error") }
                }
            case .pi:
                if type == "message_end", let message = event["message"] as? [String: Any],
                   message["role"] as? String == "assistant" {
                    let blocks = message["content"] as? [[String: Any]] ?? []
                    let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                        .joined(separator: "\n")
                    if !text.isEmpty {
                        lock.withLock { storedText = text }
                        onRawEvent?(AgentStreamEvent(kind: .text(text: String(text.prefix(4000)))))
                    }
                    if message["stopReason"] as? String == "error" {
                        lock.withLock { storedError = message["errorMessage"] as? String ?? "Pi model error" }
                    }
                } else if type == "tool_execution_start" {
                    let name = event["toolName"] as? String ?? "tool"
                    onActivity?("Using \(name)")
                    onRawEvent?(AgentStreamEvent(kind: .toolUse(id: event["toolCallId"] as? String ?? "",
                        name: name, inputJSON: "{}")))
                }
            }
        }
    }
}
