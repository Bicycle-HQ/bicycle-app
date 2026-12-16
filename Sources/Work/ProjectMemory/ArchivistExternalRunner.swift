import Base
import Foundation
import Runtime

/// These CLIs take no JSON schema, so the prompt states it and the answer is the JSON object in the agent's last text.
extension KnowledgeBaseRunner {
    static let archivistTurns = 60

    /// Blocking: call off the main actor.
    static func runArchivist(_ request: ArchivistRunRequest) -> Result<String, ArchivistRunError> {
        guard [.cursor, .opencode, .pi].contains(request.harness) else {
            return .failure(.launchFailed("\(request.harness.rawValue) has no archivist recipe here"))
        }
        guard let binary = binary(for: request.harness) else {
            return .failure(.binaryNotFound(displayName(request.harness)))
        }
        let runRequest = KnowledgeBaseRunRequest(harness: request.harness, mode: .documents, model: request.model,
                                                 effort: request.effort, repo: request.cwd, graphDatabase: nil,
                                                 cancellation: request.cancellation)
        let prompt = request.prompt + "\n\n" + PrivacyGuard.codexSentence + "\n\n"
            + "Answer with one JSON object and nothing else: no prose, no Markdown fence. It must match this "
            + "JSON schema:\n" + request.schema + "\n"
        let minutes = max(1, Int((request.timeout / 60).rounded(.up)))
        let job = Job(prompt: prompt,
                      caps: KnowledgeBaseCaps(turns: archivistTurns, steps: archivistTurns - 5, minutes: minutes,
                                              budget: archivistTurns, stopBy: archivistTurns),
                      tools: .documents, isRepair: false)
        let runDirectory = defaultRunsDirectory(repo: request.cwd)
            .appendingPathComponent("archivist-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: runDirectory) }
        let folder: RunFolder
        let launch: Launch
        do {
            folder = try RunFolder.make(at: runDirectory, request: runRequest, tools: .documents, graphTool: nil)
            launch = try self.launch(runRequest, job: job, folder: folder, graphTool: nil)
        } catch {
            return .failure(.launchFailed("the run folder could not be written: \(error.localizedDescription)"))
        }
        let stream = Stream(harness: request.harness, progress: nil, trace: TraceFile(nil))

        // These CLIs stream, so an idle timeout alone would not end a long run.
        let token = request.cancellation ?? ProcessRunner.CancelToken()
        let runToken = ProcessRunner.CancelToken()
        let timer = WallClock()
        let deadline = DispatchWorkItem { timer.fire(); runToken.cancel() }
        DispatchQueue.global(qos: .utility).asyncAfter(wallDeadline: .now() + request.timeout, execute: deadline)
        let relay = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        relay.schedule(deadline: .now(), repeating: .milliseconds(250))
        relay.setEventHandler { if token.isCancelled { runToken.cancel() } }
        relay.resume()
        defer {
            deadline.cancel()
            relay.cancel()
        }
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: binary, args: launch.args, idleTimeout: request.timeout, readerGrace: 15,
                label: ArchivistAgentCLI.label, input: .devNull,
                currentDirectory: URL(fileURLWithPath: request.cwd, isDirectory: true),
                environmentOverrides: launch.environment, cancellation: runToken,
                onStdoutLine: { stream.feed($0) }, onStarted: { stream.started($0) })
        } catch let error as ProcessRunner.RunError {
            if timer.fired { return .failure(.timedOut(seconds: request.timeout)) }
            switch error {
            case let .idle(seconds), let .toolStalled(_, seconds):
                return .failure(.timedOut(seconds: seconds))
            default:
                return .failure(.launchFailed(error.localizedDescription))
            }
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }
        let stderr = String(decoding: output.stderr.suffix(4_000), as: UTF8.self)
        if let text = stream.answerText {
            if let object = jsonObject(in: text) { return .success(object) }
            if let limit = stream.errorLimit ?? limitText(text) { return .failure(.planLimit(limit)) }
            if timer.fired { return .failure(.timedOut(seconds: request.timeout)) }
            return .failure(.unreadable(String(text.prefix(200))))
        }
        if timer.fired { return .failure(.timedOut(seconds: request.timeout)) }
        if let limit = stream.planLimit(stderr: stderr) { return .failure(.planLimit(limit)) }
        if let error = stream.error { return .failure(.failed(status: output.status, detail: error)) }
        let tail = stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400)
        return .failure(.failed(status: output.status, detail: tail.isEmpty ? "no answer" : String(tail)))
    }

    /// The whole text, or the span from its first `{` to its last `}`; nil when that is not a JSON object.
    static func jsonObject(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates = [trimmed]
        if let open = trimmed.firstIndex(of: "{"), let close = trimmed.lastIndex(of: "}"), open < close {
            candidates.append(String(trimmed[open...close]))
        }
        for candidate in candidates {
            guard let data = candidate.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] != nil else { continue }
            return candidate
        }
        return nil
    }
}
