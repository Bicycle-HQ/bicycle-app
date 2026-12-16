import Base
import Runtime
import KnowledgeBase
import Foundation

/// Codex's answer is the `-o` file (the schema'd last message); stdout is parsed for thread id, activity and trace.
/// `codex exec` reads stdin until EOF: the prompt goes on stdin (`-`), which must be closed or the run hangs.
public enum CodexRunner {

    public struct Options: Sendable {
        /// `nil` inherits the user's Codex default.
        public var model: String?
        /// Codex has no `--effort`; it goes in as `-c model_reasoning_effort="<level>"`. Accepted
        /// values vary by model.
        public var effort: String?
        /// `nil` by default, so Codex's own config governs the sandbox.
        public var sandbox: String?
        /// Five minutes of silence, where Claude's lane keeps two: Codex does not narrate long searches or reasoning.
        public var idleTimeout: TimeInterval
        public var readerGrace: TimeInterval
        /// Test seam: the binary only; the fake needs the real `-o <path>` argument.
        public var binaryOverride: String?
        public var candidateBinaries: [String]

        public init(
            model: String? = nil,
            effort: String? = nil,
            sandbox: String? = nil,
            idleTimeout: TimeInterval = 300,
            readerGrace: TimeInterval = 15,
            binaryOverride: String? = nil,
            candidateBinaries: [String] = LoginShellPath.directories.map { $0 + "/codex" }
        ) {
            self.model = model
            self.effort = effort
            self.sandbox = sandbox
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

    public struct Paths: Sendable, Equatable {
        public let schema: String
        public let output: String
        public init(schema: String, output: String) {
            self.schema = schema
            self.output = output
        }
    }

    /// Strict structured outputs need every property required and no unknown keys, so optional fields
    /// become required-but-nullable, and `facts` and `records` travel as JSON strings.
    static let outputSchemaJSON: String = strictOutputSchema(LookupRunner.schemaJSON)

    /// A presentation run needs its plan contract on the wire as well as in the prompt.
    static func outputSchema(for request: LookupRequest) -> String {
        strictOutputSchema(LookupRunner.schema(for: request))
    }

    /// Holds a quiet run at most twice more when the Codex tree used a second of CPU or wrote its session file in the window.
    private static func stillWorking(threadID: ThreadIDBox) -> ProcessRunner.StillWorking {
        ProcessRunner.StillWorking(cap: 2) { _, cpu in
            var reasons: [String] = []
            if cpu >= 1 { reasons.append(String(format: "cpu+%.1fs", cpu)) }
            if let age = threadID.value.flatMap(sessionFileAge(thread:)), age < 300 {
                reasons.append("session-file-written=\(Int(age))s-ago")
            }
            return reasons.isEmpty ? nil : reasons.joined(separator: ",")
        }
    }

    /// Looks in today's and yesterday's session folders.
    static func sessionFileAge(thread: String) -> TimeInterval? {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
        let calendar = Calendar(identifier: .gregorian)
        for offset in [0, -1] {
            guard let day = calendar.date(byAdding: .day, value: offset, to: Date()) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            let folder = root.appendingPathComponent(String(format: "%04d/%02d/%02d", parts.year ?? 0,
                                                            parts.month ?? 0, parts.day ?? 0))
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            if let name = names.first(where: { $0.hasSuffix("-\(thread).jsonl") }),
               let attributes = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path),
               let modified = attributes[.modificationDate] as? Date {
                return Date().timeIntervalSince(modified)
            }
        }
        return nil
    }

    private static func strictOutputSchema(_ source: String) -> String {
        guard let data = source.data(using: .utf8),
              let loose = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return source
        }
        let strict = strictSchema(loose, path: [])
        guard JSONSerialization.isValidJSONObject(strict),
              let encoded = try? JSONSerialization.data(withJSONObject: strict, options: [.sortedKeys]) else {
            return source
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    /// Dropped from the Codex copy only: strict mode rejects `allOf` + `if`/`then`.
    /// `PresentationSkill.missingPlanFields` checks them after the reply.
    static let strictUnsupportedKeywords: Set<String> = [
        "allOf", "not", "if", "then", "else", "dependentRequired", "dependentSchemas",
        "patternProperties", "unevaluatedProperties", "propertyNames", "minProperties",
        "maxProperties", "unevaluatedItems", "contains", "minContains", "maxContains",
        "uniqueItems", "$schema", "$id",
    ]

    private static func strictSchema(_ value: Any, path: [String]) -> Any {
        guard var schema = value as? [String: Any] else { return value }
        // Strict mode rejects a `$ref` with any sibling keyword, so the Codex copy keeps the `$ref`
        // alone.
        if let ref = schema["$ref"] { return ["$ref": ref] }

        for key in strictUnsupportedKeywords { schema[key] = nil }
        // Strict mode takes `anyOf` but not `oneOf`.
        if let alternatives = schema.removeValue(forKey: "oneOf") {
            schema["anyOf"] = alternatives
        }

        if let items = schema["items"] {
            schema["items"] = strictSchema(items, path: path + ["[]"])
        }
        if let alternatives = schema["anyOf"] as? [Any] {
            schema["anyOf"] = alternatives.map { strictSchema($0, path: path) }
        }
        if let definitions = schema["$defs"] as? [String: Any] {
            schema["$defs"] = definitions.mapValues { strictSchema($0, path: ["$defs"]) }
        }

        let isObject = schema["type"] as? String == "object" || schema["properties"] != nil
        guard isObject else { return schema }

        let properties = schema["properties"] as? [String: Any] ?? [:]
        let originallyRequired = Set(schema["required"] as? [String] ?? [])
        var strictProperties: [String: Any] = [:]
        for key in properties.keys.sorted() {
            let child: Any
            if path.isEmpty && key == "facts" {
                child = [
                    "type": "string",
                    "description": "A compact JSON array of fact objects, or [] when there are none."
                ]
            } else if path.isEmpty && key == "records" {
                child = [
                    "type": "string",
                    "description": "A compact JSON array of record objects, one per item, at most 50, or [] when there are none."
                ]
            } else {
                child = strictSchema(properties[key]!, path: path + [key])
            }
            strictProperties[key] = originallyRequired.contains(key)
                ? child
                : ["anyOf": [child, ["type": "null"]]]
        }
        schema["properties"] = strictProperties
        schema["required"] = properties.keys.sorted()
        schema["additionalProperties"] = false
        return schema
    }

    /// Pinned by a test: a missing `-` hangs, `--search` must precede `exec`, and Canvas never invents
    /// a sandbox.
    static func arguments(for request: LookupRequest, paths: Paths, options: Options) -> [String] {
        // `--search` is a global flag, so it precedes `exec`.
        // With approval policy never, every MCP call fails; `--approve-for-me` rejects `--sandbox`, so review is set here.
        var args = ["--search", "exec", "-c", "approval_policy=\"on-request\"",
                    "-c", "approvals_reviewer=\"auto_review\""]
        // Browser tools: an HTTP MCP server for this run only; `http_headers` carries the bearer token
        // (verified on codex 0.164).
        if let tools = request.browserTools {
            let server = "mcp_servers.\(BrowserToolsEndpoint.serverName)"
            args += ["-c", "\(server).url=\(tomlString(tools.url))",
                     "-c", "\(server).http_headers={Authorization=\(tomlString("Bearer " + tools.token))}"]
        }
        // Exec options, so a resumed or forked thread gets them too.
        for folder in request.addedDirectories {
            args += ["--add-dir", folder]
        }
        // `exec resume` and `exec fork` take neither `-C` nor `-s`, so the sandbox goes in as config.
        if let (subcommand, threadID) = continuation(of: request) {
            args += [subcommand, threadID]
            if let sandbox = options.sandbox {
                args += ["-c", "sandbox_mode=\"\(sandbox)\""]
            }
        } else {
            args += ["-C", request.cwd]
        }
        args += ["--skip-git-repo-check"]
        // Feeds the pane; the answer still comes only from the `-o` file.
        args += ["--json"]
        // `-i` takes several values, so it goes before a flag; placed last it would take the stdin `-`
        // as an image.
        for path in DocumentImageFiles.imagePaths(in: request.brief) {
            if FileManager.default.fileExists(atPath: path) {
                args += ["-i", path]
            } else {
                Trace.line("codex image skipped: no file at \(path)")
            }
        }
        args += ["--output-schema", paths.schema, "-o", paths.output]
        if let model = options.model {
            args += ["-m", model]
        }
        if let effort = sentEffort(options) {
            args += ["-c", "model_reasoning_effort=\"\(effort)\""]
        }
        // No sandbox unless the person chose one.
        if continuation(of: request) == nil, let sandbox = options.sandbox {
            args += ["-s", sandbox]
        }
        args.append("-")
        return args
    }

    static func sentEffort(_ options: Options) -> String? {
        guard let requested = options.effort else { return nil }
        guard let model = options.model,
              let known = ReasoningEffort(rawValue: requested) else { return requested }
        return CodexHarness.compatibleEffort(known, model: model).flagValue
    }

    static func tomlString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// `resume` joins the board's or task's thread; `fork` copies one another run is still writing to.
    /// `nil` starts a new thread.
    static func continuation(of request: LookupRequest) -> (subcommand: String, threadID: String)? {
        if let threadID = request.resumeID { return ("resume", threadID) }
        // `parentSessionID` may be a Claude session, which Codex cannot fork.
        if let threadID = request.forkSessionID { return ("fork", threadID) }
        return nil
    }

    static let forkedLine = "This is a new task, separate from any unfinished work earlier in this thread; "
        + "another agent is still doing that work. Do only what is asked below.\n\n"

    /// Derived so the two paragraphs, one sentence apart, cannot drift.
    static let coldRoleStatement = LookupRunner.roleStatement.replacingOccurrences(
        of: "You keep this session across questions, so build on what you already read "
            + "and never re-read what you know.",
        with: "You start cold each time."
    )

    /// A run that resumes the board's thread is told it keeps its session; a new thread starts cold.
    static func roleStatement(for request: LookupRequest) -> String {
        continuation(of: request) == nil ? coldRoleStatement : LookupRunner.roleStatement
    }

    /// No READ-ONLY sentence, as in `LookupRunner.prompt`: the same brief must not be refused by Codex
    /// and carried out by Claude.
    static func prompt(for request: LookupRequest, connectedMCPServers: [String] = []) -> String {
        """
        \(roleStatement(for: request))

        \(ConnectedMCPServers.rule(naming: connectedMCPServers))

        \(PrivacyGuard.codexSentence)

        \(LookupRunner.worktreeSentence(for: request))Do what the brief asks — answer it if it is \
        a question, carry it out if it asks for something to be done, teach \
        it if it asks to understand something — and \
        report back, as JSON matching the schema you were given: `detail` is \
        the full answer in plain text, naming files and symbols.

        \(LookupRunner.reportRules)

        \(LookupRunner.structuredFieldsRules)

        \(request.imageRulesBlock)\(request.slidesCapabilityBlock)\(request.browserToolsBlock)\(request.researchWikiInstructions)

        \(continuation(of: request)?.subcommand == "fork" ? forkedLine : "")\(request.briefBlock)
        """
    }

    /// Codex's schema support makes this the bare JSON object; anything else is a failure.
    static func parse(_ data: Data) -> Result<LookupAnswer, LookupFailure> {
        guard !data.isEmpty,
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(.envelopeUnparseable(String(decoding: data.prefix(200), as: UTF8.self)))
        }
        return LookupRunner.answer(from: payload, costUSD: nil, sessionID: nil)
    }

    static func lineReporter(
        _ onActivity: (@Sendable (String) -> Void)?,
        onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?
    ) -> (@Sendable (String) -> Void)? {
        guard onActivity != nil || onRawEvent != nil else { return nil }
        return { line in
            for event in AgentStreamEvent.decodeCodex(line: line) { onRawEvent?(event) }
            if let sentence = LookupActivity.describe(codexLine: line) { onActivity?(sentence) }
        }
    }

    /// API failures in `--json` mode are JSON events on stdout; the stdout event wins over stderr
    /// noise.
    static func failureDiagnostic(stderr: Data, stdout: Data) -> String {
        AgentRunFailureReason.pick(stderr: stderr, stdout: stdout).reason
    }

    /// One MCP server with an expired credential can stop Codex starting; that `AuthRequired` shape
    /// becomes a recovery instruction, with the full diagnostic kept.
    static func commandFailure(status: Int32, stderr: Data, stdout: Data) -> LookupFailure {
        let diagnostic = failureDiagnostic(stderr: stderr, stdout: stdout)
        guard isExpiredMCPAuthentication(diagnostic) else {
            return .commandFailed(status: status, stderr: diagnostic)
        }
        let connection = mcpConnectionName(in: diagnostic)
            .map { "the \($0) MCP connection" }
            ?? "an MCP connection"
        return .commandFailedExplained(
            status: status, stderr: diagnostic,
            reason: "the agent could not start because \(connection)'s sign-in expired; reconnect it in Codex and try again")
    }

    private static func isExpiredMCPAuthentication(_ stderr: String) -> Bool {
        let lowered = stderr.lowercased()
        return lowered.contains("invalid_token")
            && (lowered.contains("authrequired") || lowered.contains("www_authenticate"))
            && (lowered.contains("rmcp") || lowered.contains("mcp"))
    }

    /// The protected-resource URL's first host label names the server; without it the recovery sentence
    /// stays generic.
    private static func mcpConnectionName(in stderr: String) -> String? {
        let marker = "resource_metadata=\""
        guard let markerRange = stderr.range(of: marker, options: .caseInsensitive) else {
            return nil
        }
        let tail = stderr[markerRange.upperBound...]
        guard let quote = tail.firstIndex(of: "\"") else { return nil }
        let rawURL = String(tail[..<quote])
        guard let host = URL(string: rawURL)?.host,
              let firstLabel = host.split(separator: ".").first else { return nil }
        let name = firstLabel.split(separator: "-").first.map(String.init) ?? String(firstLabel)
        return name.isEmpty ? nil : name
    }

    /// Blocking, like `LookupRunner.run`.
    public static func run(
        _ request: LookupRequest,
        options: Options = Options(),
        cancellation: ProcessRunner.CancelToken? = nil,
        onActivity: (@Sendable (String) -> Void)? = nil,
        onRawEvent: (@Sendable (AgentStreamEvent) -> Void)? = nil
    ) -> Result<LookupAnswer, LookupFailure> {
        guard let binary = options.resolvedBinary() else { return .failure(.binaryNotFound(.codex)) }
        // A run that would fill the disk is not started (see `AgentDiskCheck`).
        if let lowDisk = AgentDiskCheck.blocking(cwd: request.cwd, runID: request.runID) {
            return .failure(lowDisk)
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-codex-\(request.runID.uuidString.lowercased())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            return .failure(.launchFailed("could not create the run's scratch directory: \(error.localizedDescription)"))
        }
        defer { try? FileManager.default.removeItem(at: workDir) }
        let paths = Paths(schema: workDir.appendingPathComponent("schema.json").path,
                          output: workDir.appendingPathComponent("last.json").path)
        do {
            try Self.outputSchema(for: request).write(toFile: paths.schema, atomically: true, encoding: .utf8)
        } catch {
            return .failure(.launchFailed("could not write the answer schema: \(error.localizedDescription)"))
        }

        let threadID = ThreadIDBox()
        let reporter = Self.lineReporter(onActivity, onRawEvent: onRawEvent, threadID: threadID,
                                         request: request)
        // A model this Codex account does not list is refused, never dropped for Codex's default.
        // `BackgroundRoutePlan` normally stops it first; this guards paths that reach the runner directly.
        let sent = options
        let modelDecision = CodexModelList.decide(sent.model)
        if modelDecision.reason == "not_listed" {
            Trace.line("codex model refused run=\(request.runID.uuidString.lowercased().prefix(8))"
                       + " requested=\(modelDecision.requested ?? "none") reason=not in models_cache.json list")
            return .failure(.launchFailed("Codex can't run \(modelDecision.requested ?? "that model") on this account."))
        }
        let servers = ConnectedMCPServers.codexNames()
        let promptText = prompt(for: request, connectedMCPServers: servers)
        let args = arguments(for: request, paths: paths, options: sent)
        let recorder = AgentRunRecorder(
            runID: request.runID, harness: HarnessID.codex.rawValue, binary: binary, args: args,
            prompt: promptText, model: sent.model, effort: Self.sentEffort(sent),
            governance: sent.sandbox,
            mcpServers: servers + (request.browserTools == nil ? [] : [BrowserToolsEndpoint.serverName]),
            authMode: AgentAuthMode.codex(),
            modelRequested: modelDecision.requested, modelDecision: modelDecision.reason)
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: binary,
                args: args,
                idleTimeout: sent.idleTimeout,
                readerGrace: sent.readerGrace,
                label: ProcessRunner.lookupLabel,
                input: .data(Data(promptText.utf8)),
                currentDirectory: URL(fileURLWithPath: request.cwd, isDirectory: true),
                environmentOverrides: AgentEnvironment.overrides(),
                cancellation: cancellation,
                stillWorking: Self.stillWorking(threadID: threadID),
                onStdoutLine: recorder.wrap(reporter)
            )
            recorder.finish(output)
        } catch let error as ProcessRunner.RunError {
            recorder.finish(error: error)
            switch error {
            case .binaryNotFound: return .failure(.binaryNotFound(.codex))
            case let .launchFailed(detail): return .failure(.launchFailed(detail))
            // No partial: Codex's answer is the `-o` file, written only at exit.
            case let .idle(seconds):
                // A run that wrote its answer and then sat silent has finished.
                if let data = try? Data(contentsOf: URL(fileURLWithPath: paths.output)), !data.isEmpty,
                   case let .success(answer) = parse(data) {
                    Trace.line("lookup idle after answering run=\(request.runID.uuidString.lowercased().prefix(8))"
                               + " silent=\(Int(seconds))s outcome=answer-taken")
                    return .success(LookupAnswer(spoken: answer.spoken, detail: answer.detail,
                                                 costUSD: answer.costUSD, sessionID: threadID.value,
                                                 facts: answer.facts, records: answer.records, terms: answer.terms,
                                                 debrief: answer.debrief, units: answer.units,
                                                 media: answer.media, preview: answer.preview,
                                                 recipe: answer.recipe, mode: answer.mode,
                                                 promise: answer.promise, usualAnswer: answer.usualAnswer,
                                                 followUps: answer.followUps, memories: answer.memories,
                                                 report: answer.report, images: answer.images, verdict: answer.verdict))
                }
                return .failure(.idle(seconds: seconds, partial: nil))
            // Codex passes no tool-call book, so this cannot fire.
            case let .toolStalled(tool, seconds): return .failure(.toolStalled(tool: tool, seconds: seconds, partial: nil))
            case .incompleteOutput: return .failure(.incompleteOutput)
            case .incompleteInput: return .failure(.launchFailed("the question was not fully delivered before codex exited"))
            case .cancelled: return .failure(.cancelled)
            }
        } catch {
            recorder.finish(error: error)
            return .failure(.launchFailed(error.localizedDescription))
        }

        guard output.status == 0 else {
            return .failure(commandFailure(status: output.status, stderr: output.stderr, stdout: output.stdout))
        }
        let data = (try? Data(contentsOf: URL(fileURLWithPath: paths.output))) ?? Data()
        return parse(data).map { answer in
            var result = LookupAnswer(spoken: answer.spoken, detail: answer.detail,
                                costUSD: answer.costUSD, sessionID: threadID.value,
                                facts: answer.facts, records: answer.records, terms: answer.terms,
                                debrief: answer.debrief, units: answer.units,
                                media: answer.media, preview: answer.preview,
                                recipe: answer.recipe, mode: answer.mode,
                                promise: answer.promise, usualAnswer: answer.usualAnswer,
                                followUps: answer.followUps, memories: answer.memories,
                                report: answer.report, images: answer.images, verdict: answer.verdict)
            result.inputTokens = answer.inputTokens
            result.outputTokens = answer.outputTokens
            result.plan = answer.plan
            if let skill = request.presentationSkill {
                result.planSkill = skill.tag
                result.planMissing = skill.missingPlanFields(LookupRunner.planObject(answer.plan))
            }
            return result
        }
    }

    private final class ThreadIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        func set(_ id: String) { lock.lock(); stored = id; lock.unlock() }
        var value: String? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private static func lineReporter(_ onActivity: (@Sendable (String) -> Void)?,
                                     onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?,
                                     threadID: ThreadIDBox,
                                     request: LookupRequest) -> (@Sendable (String) -> Void) {
        let cwd = request.cwd, board = request.boardID, allow = request.addedDirectories
        let label = "codex " + PrivacyGuard.label(for: request)
        return { line in
            if let data = line.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if object["type"] as? String == "thread.started",
                   let id = (object["thread_id"] as? String) ?? (object["threadId"] as? String) {
                    threadID.set(id)
                }
                // Codex has no hook, so its commands run through `PrivacyGuard`'s rules after the fact.
                if let command = Self.startedCommand(object) {
                    DispatchQueue.global(qos: .utility).async {
                        PrivacyGuard.observe(command: command, cwd: cwd, label: label, board: board,
                                             allow: allow)
                    }
                }
                // The feed cuts "Running: …" near 80 characters, so a test command also goes in whole
                // for measurement.
                if let command = Self.startedCommand(object), RunMeasurement.isTestCommand(command) {
                    onActivity?(RunMeasurement.testPrefix + String(command.prefix(300)))
                }
            }
            for event in AgentStreamEvent.decodeCodex(line: line) { onRawEvent?(event) }
            if let sentence = LookupActivity.describe(codexLine: line) { onActivity?(sentence) }
        }
    }

    static func startedCommand(_ object: [String: Any]) -> String? {
        guard object["type"] as? String == "item.started",
              let item = object["item"] as? [String: Any],
              item["type"] as? String == "command_execution" else { return nil }
        if let command = item["command"] as? String { return command }
        if let parts = item["command"] as? [String] { return parts.joined(separator: " ") }
        return nil
    }
}
