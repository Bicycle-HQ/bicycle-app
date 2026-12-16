import Base
import Runtime
import KnowledgeBase
import Foundation

/// A plain command line the person described in Settings: run once per brief, answer read from stdout.
public struct ManifestHarness: CustomAgentHarness {
    public let agent: CustomAgent

    public init(agent: CustomAgent) { self.agent = agent }

    private var resumable: Bool { agent.resumeArgs?.isEmpty == false && agent.sessionPath != nil }

    public var capabilities: HarnessCapabilities {
        HarnessCapabilities(resume: resumable ? .learnedAfterRun : .none, forksParentSession: false,
                            interactiveApprovals: false, modelSelection: agent.models?.isEmpty == false,
                            governance: .none, runOutlivesCanvas: false)
    }
    public var dispatchModels: [(id: String, name: String)] { (agent.models ?? []).map { ($0, $0) } }
    public var defaultRunSettings: HarnessRunSettings { HarnessRunSettings(model: agent.models?.first) }
    public func settings(from choice: DispatchChoice) -> HarnessRunSettings {
        HarnessRunSettings(model: choice.model)
    }

    /// Read-only and resume arguments go just before the first argument that carries the prompt.
    func arguments(_ request: LookupRequest, settings: HarnessRunSettings, prompt: String) -> [String] {
        var extras = readOnly(settings) ? agent.readOnlyArgs ?? [] : []
        if request.resumeID != nil { extras += agent.resumeArgs ?? [] }
        var template = agent.args
        if !template.contains(where: { $0.contains("{prompt}") }) { template.append("{prompt}") }
        let at = template.firstIndex { $0.contains("{prompt}") } ?? template.endIndex
        template.insert(contentsOf: extras, at: at)
        let model = settings.model.flatMap { $0 == "default" ? nil : $0 }
        return Self.fill(template, ["prompt": prompt, "model": model, "cwd": request.cwd,
                                    "resume": request.resumeID])
    }

    /// An argument whose placeholder has no value is left out; a bare placeholder takes its flag with it.
    static func fill(_ template: [String], _ values: [String: String?]) -> [String] {
        var out: [String] = []
        for arg in template {
            var filled = arg
            var missing = false
            for (key, value) in values where arg.contains("{\(key)}") {
                guard let value, !value.isEmpty else { missing = true; break }
                filled = filled.replacingOccurrences(of: "{\(key)}", with: value)
            }
            if missing {
                if arg.hasPrefix("{"), arg.hasSuffix("}"), out.last?.hasPrefix("-") == true { out.removeLast() }
                continue
            }
            out.append(filled)
        }
        return out
    }

    public func run(_ request: LookupRequest, settings: HarnessRunSettings,
                    cancellation: ProcessRunner.CancelToken?,
                    permissionHandler: AgentConversation.PermissionHandler?,
                    onActivity: (@Sendable (String) -> Void)?,
                    onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure> {
        guard let binary = executablePath() else { return .failure(.binaryNotFound(id)) }
        let prompt = ExternalHarnessRunner.prompt(request, mcpServers: [])
        let args = arguments(request, settings: settings, prompt: prompt)
        let lines = JSONLines(agent: agent)
        let recorder = recorder(request, binary: binary, args: args, prompt: prompt, settings: settings)
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(binary: binary, args: args, idleTimeout: 300, readerGrace: 15,
                label: ProcessRunner.lookupLabel, input: .devNull,
                currentDirectory: URL(fileURLWithPath: request.cwd, isDirectory: true),
                environmentOverrides: AgentEnvironment.overrides(), cancellation: cancellation,
                onStdoutLine: { recorder.sawStdoutLine(); lines.accept($0) })
            recorder.finish(output)
        } catch let error as ProcessRunner.RunError {
            recorder.finish(error: error)
            return .failure(ExternalHarnessRunner.failure(error, id: id, partial: lines.text))
        } catch {
            recorder.finish(error: error)
            return .failure(.launchFailed(error.localizedDescription))
        }
        if output.status != 0 {
            let diagnostic = AgentRunFailureReason.pick(stderr: output.stderr, stdout: output.stdout).reason
            return .failure(.commandFailed(status: output.status, stderr: diagnostic))
        }
        let text = agent.output == .jsonLines ? lines.text : String(decoding: output.stdout, as: UTF8.self)
        guard let text, !text.isEmpty else {
            return .failure(.envelopeUnparseable("\(agent.name) printed no answer"))
        }
        onRawEvent?(AgentStreamEvent(kind: .text(text: String(text.prefix(4000)))))
        return ExternalHarnessRunner.parse(text: text, sessionID: lines.session)
    }

    /// The last line's value at `textPath` is the answer; `sessionPath` names the session to resume.
    private final class JSONLines: @unchecked Sendable {
        private let lock = NSLock()
        private let agent: CustomAgent
        private var storedText: String?
        private var storedSession: String?
        var text: String? { lock.withLock { storedText } }
        var session: String? { lock.withLock { storedSession } }

        init(agent: CustomAgent) { self.agent = agent }

        func accept(_ line: String) {
            guard agent.output == .jsonLines,
                  let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else { return }
            let text = agent.textPath.flatMap { Self.value(at: $0, in: object) as? String }
            let session = agent.sessionPath.flatMap { Self.value(at: $0, in: object) as? String }
            lock.withLock {
                if let text, !text.isEmpty { storedText = text }
                if let session { storedSession = session }
            }
        }

        static func value(at path: String, in object: Any) -> Any? {
            path.split(separator: ".").reduce(Optional(object)) { node, key in
                if let dictionary = node as? [String: Any] { return dictionary[String(key)] }
                if let array = node as? [Any], let index = Int(key), array.indices.contains(index) { return array[index] }
                return nil
            }
        }
    }
}
