import Base
import Runtime
import KnowledgeBase
import Foundation

/// An Agent Client Protocol agent: JSON-RPC 2.0 over its stdin and stdout (agentclientprotocol.com, v1).
/// Bicycle is the client: it answers the agent's file reads, its file writes when edits are allowed, and
/// its permission questions through the same handler the Claude runs use.
public struct AcpHarness: CustomAgentHarness {
    public let agent: CustomAgent

    public init(agent: CustomAgent) { self.agent = agent }

    public var capabilities: HarnessCapabilities {
        HarnessCapabilities(resume: agent.loadSession == true ? .learnedAfterRun : .none,
                            forksParentSession: false, interactiveApprovals: true, modelSelection: false,
                            governance: .none, runOutlivesCanvas: false)
    }
    public var dispatchModels: [(id: String, name: String)] { [] }
    public var defaultRunSettings: HarnessRunSettings { HarnessRunSettings() }
    public func settings(from choice: DispatchChoice) -> HarnessRunSettings { HarnessRunSettings() }

    public func run(_ request: LookupRequest, settings: HarnessRunSettings,
                    cancellation: ProcessRunner.CancelToken?,
                    permissionHandler: AgentConversation.PermissionHandler?,
                    onActivity: (@Sendable (String) -> Void)?,
                    onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure> {
        guard let binary = executablePath() else { return .failure(.binaryNotFound(id)) }
        let prompt = ExternalHarnessRunner.prompt(request, mcpServers: [])
        let client = AcpClient(request: request, prompt: prompt, canWrite: !readOnly(settings),
                               permissionHandler: permissionHandler, onActivity: onActivity,
                               onAdvertised: { [slug = agent.slug] in CustomAgentStore.noteLoadSession($0, slug: slug) })
        let recorder = recorder(request, binary: binary, args: agent.args, prompt: prompt, settings: settings)
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(binary: binary, args: agent.args, idleTimeout: 300, readerGrace: 15,
                label: ProcessRunner.lookupLabel, input: .interactive(client.channel),
                currentDirectory: URL(fileURLWithPath: request.cwd, isDirectory: true),
                environmentOverrides: AgentEnvironment.overrides(), cancellation: cancellation,
                onStdoutLine: { recorder.sawStdoutLine(); client.accept($0) },
                onStarted: { client.started($0) })
            recorder.finish(output)
        } catch let error as ProcessRunner.RunError {
            recorder.finish(error: error)
            return .failure(ExternalHarnessRunner.failure(error, id: id, partial: client.text))
        } catch {
            recorder.finish(error: error)
            return .failure(.launchFailed(error.localizedDescription))
        }
        if let error = client.error { return .failure(.agentError(error)) }
        guard client.stopReason != nil else {
            let diagnostic = AgentRunFailureReason.pick(stderr: output.stderr, stdout: output.stdout).reason
            return .failure(.commandFailed(status: output.status, stderr: diagnostic))
        }
        guard let text = client.text, !text.isEmpty else {
            return .failure(.envelopeUnparseable("\(agent.name) ended its turn (\(client.stopReason ?? "")) with no answer"))
        }
        onRawEvent?(AgentStreamEvent(kind: .text(text: String(text.prefix(4000)))))
        return ExternalHarnessRunner.parse(text: text, sessionID: client.sessionID)
    }
}

/// One prompt turn: initialize → session/new or session/load → session/prompt, then stdin closes.
final class AcpClient: @unchecked Sendable {
    let channel = ProcessRunner.StdinChannel()
    private let lock = NSLock()
    private let request: LookupRequest
    private let prompt: String
    private let canWrite: Bool
    private let permissionHandler: AgentConversation.PermissionHandler?
    private let onActivity: (@Sendable (String) -> Void)?
    private let onAdvertised: @Sendable (Bool) -> Void
    private var process: Process?
    private var prompting = false
    private var storedText = ""
    private var storedSession: String?
    private var storedStop: String?
    private var storedError: String?

    var text: String? { lock.withLock { storedText.isEmpty ? nil : storedText } }
    var sessionID: String? { lock.withLock { storedSession } }
    var stopReason: String? { lock.withLock { storedStop } }
    var error: String? { lock.withLock { storedError } }

    private enum Step: Int { case initialize, session, prompt }

    /// Edits and deletions are refused outright while the agent is read-only.
    static let writeKinds: Set<String> = ["edit", "delete", "move"]
    static let readKinds: Set<String> = ["read", "search", "fetch", "think"]
    /// So `PermissionPolicy` and the broker's wording treat an ACP tool call like the Claude tool it matches.
    static let toolNames = ["read": "Read", "search": "Grep", "fetch": "WebFetch", "edit": "Edit", "execute": "Bash"]

    init(request: LookupRequest, prompt: String, canWrite: Bool,
         permissionHandler: AgentConversation.PermissionHandler?,
         onActivity: (@Sendable (String) -> Void)?, onAdvertised: @escaping @Sendable (Bool) -> Void) {
        self.request = request
        self.prompt = prompt
        self.canWrite = canWrite
        self.permissionHandler = permissionHandler
        self.onActivity = onActivity
        self.onAdvertised = onAdvertised
        send(id: Step.initialize.rawValue, method: "initialize", params: [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": true, "writeTextFile": canWrite], "terminal": false],
            "clientInfo": ["name": "bicycle", "title": "Bicycle", "version": "1"],
        ])
    }

    func started(_ process: Process) { lock.withLock { self.process = process } }

    func accept(_ line: String) {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        let params = message["params"] as? [String: Any] ?? [:]
        if let method = message["method"] as? String {
            if let id = message["id"] { answer(id: id, method: method, params: params) }
            else if method == "session/update" { update(params["update"] as? [String: Any] ?? [:]) }
            return
        }
        guard let raw = message["id"] as? Int, let step = Step(rawValue: raw) else { return }
        if let error = message["error"] as? [String: Any] {
            let text = error["message"] as? String ?? "the agent refused the request"
            finish(error: text.lowercased().contains("auth")
                   ? "it needs you to sign in. Run it once in Terminal, sign in, then try again" : text)
            return
        }
        let result = message["result"] as? [String: Any] ?? [:]
        switch step {
        case .initialize:
            let loads = (result["agentCapabilities"] as? [String: Any])?["loadSession"] as? Bool ?? false
            onAdvertised(loads)
            if let resume = request.resumeID, loads {
                lock.withLock { storedSession = resume }
                send(id: Step.session.rawValue, method: "session/load",
                     params: ["sessionId": resume, "cwd": request.cwd, "mcpServers": [Any]()])
            } else {
                send(id: Step.session.rawValue, method: "session/new",
                     params: ["cwd": request.cwd, "mcpServers": [Any]()])
            }
        case .session:
            let session: String? = lock.withLock {
                if let minted = result["sessionId"] as? String { storedSession = minted }
                prompting = true
                return storedSession
            }
            guard let session else { finish(error: "the agent started no session"); return }
            send(id: Step.prompt.rawValue, method: "session/prompt",
                 params: ["sessionId": session, "prompt": [["type": "text", "text": prompt]]])
        case .prompt:
            lock.withLock { storedStop = result["stopReason"] as? String ?? "end_turn" }
            finish(error: nil)
        }
    }

    /// History replayed by `session/load` arrives before `prompting` and is not part of this answer.
    private func update(_ update: [String: Any]) {
        guard lock.withLock({ prompting }) else { return }
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            let content = update["content"] as? [String: Any]
            guard let chunk = (content?["text"] ?? update["text"]) as? String else { return }
            lock.withLock { storedText += chunk }
        case "tool_call":
            // The answer is what the agent says after its last tool call.
            lock.withLock { storedText = "" }
            onActivity?("Using \(update["title"] as? String ?? "a tool")")
        default:
            break
        }
    }

    private func answer(id: Any, method: String, params: [String: Any]) {
        switch method {
        case "session/request_permission":
            askPermission(id: id, params: params)
        case "fs/read_text_file":
            guard let path = params["path"] as? String,
                  let content = try? String(contentsOfFile: path, encoding: .utf8) else {
                return reply(id: id, error: "Bicycle could not read that file")
            }
            let lines = content.components(separatedBy: "\n")
            let start = max(0, (params["line"] as? Int ?? 1) - 1)
            let end = (params["limit"] as? Int).map { min(lines.count, start + $0) } ?? lines.count
            reply(id: id, result: ["content": start < end ? lines[start..<end].joined(separator: "\n") : ""])
        case "fs/write_text_file":
            guard canWrite else {
                return reply(id: id, error: "Bicycle runs this agent read-only. Turn on file edits for it in Settings.")
            }
            guard let path = params["path"] as? String, let content = params["content"] as? String else {
                return reply(id: id, error: "path and content are required")
            }
            do {
                let url = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
                reply(id: id, result: [:])
            } catch {
                reply(id: id, error: error.localizedDescription)
            }
        default:
            reply(id: id, error: "Bicycle does not support \(method)", code: -32601)
        }
    }

    private func askPermission(id: Any, params: [String: Any]) {
        let call = params["toolCall"] as? [String: Any] ?? [:]
        var optionIDs: [String: String] = [:]
        for option in params["options"] as? [[String: Any]] ?? [] {
            if let kind = option["kind"] as? String, let optionID = option["optionId"] as? String,
               optionIDs[kind] == nil { optionIDs[kind] = optionID }
        }
        let kind = call["kind"] as? String ?? "other"
        let requestID = JSONObject(["id": id])
        if Self.writeKinds.contains(kind), !canWrite { return choose(["reject_once", "reject_always"], optionIDs, requestID) }
        guard let permissionHandler else {
            return choose(Self.readKinds.contains(kind) ? ["allow_once", "allow_always"] : ["reject_once"],
                          optionIDs, requestID)
        }
        let title = call["title"] as? String ?? kind
        var input = call["rawInput"] as? [String: Any] ?? [:]
        if input["file_path"] == nil,
           let path = (call["locations"] as? [[String: Any]])?.first?["path"] as? String {
            input["file_path"] = path
        }
        let permission = PermissionRequest(
            requestID: UUID().uuidString, toolName: Self.toolNames[kind] ?? title, displayName: title,
            input: JSONObject(input), description: title, suggestions: [],
            toolUseID: call["toolCallId"] as? String ?? "")
        Task { [self] in
            switch await permissionHandler(permission) {
            case .allow, .answered: choose(["allow_once", "allow_always"], optionIDs, requestID)
            case .allowWithSuggestion: choose(["allow_always", "allow_once"], optionIDs, requestID)
            case .deny: choose(["reject_once", "reject_always"], optionIDs, requestID)
            }
        }
    }

    /// The first offered option of the preferred kinds; none offered cancels.
    private func choose(_ kinds: [String], _ optionIDs: [String: String], _ request: JSONObject) {
        let id = request.storage["id"] as Any
        guard let optionID = kinds.lazy.compactMap({ optionIDs[$0] }).first else {
            return reply(id: id, result: ["outcome": ["outcome": "cancelled"]])
        }
        reply(id: id, result: ["outcome": ["outcome": "selected", "optionId": optionID]])
    }

    /// Stdin closes so the agent can exit; one that keeps running is stopped after a short grace.
    private func finish(error: String?) {
        lock.withLock { if let error, storedError == nil { storedError = error } }
        channel.close()
        let process = lock.withLock { self.process }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process?.isRunning == true { process?.terminate() }
        }
    }

    private func send(id: Int, method: String, params: [String: Any]) {
        write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    private func reply(id: Any, result: [String: Any]) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func reply(id: Any, error message: String, code: Int = -32000) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func write(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]),
              let line = String(data: data, encoding: .utf8) else { return }
        channel.send(line)
    }
}
