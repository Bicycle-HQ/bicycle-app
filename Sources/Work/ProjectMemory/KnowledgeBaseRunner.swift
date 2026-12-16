import Base
import KnowledgeBase
import Runtime
import Foundation

public struct KnowledgeBasePatchInput: Sendable, Equatable {
    /// `git diff --stat <since>..HEAD`.
    public var diffStat: String
    public var added: [String]
    public var modified: [String]
    public var deleted: [String]
    /// Strongest first.
    public var neighbours: [String]
    public var currentOverview: String
    /// Keyed "subsystems/<slug>" or "flows/<slug>".
    public var documents: [String: String]
    /// Nil matches them by text instead of saved citations.
    public var affected: [String]?
    /// Nil matches them by text instead of saved citations.
    public var uncited: [String]?
    /// No code graph: the prompt says to read the changed documents with the file-read tool.
    public var documentsOnly: Bool

    public init(diffStat: String, added: [String], modified: [String], deleted: [String], neighbours: [String],
                currentOverview: String, documents: [String: String], affected: [String]? = nil,
                uncited: [String]? = nil, documentsOnly: Bool = false) {
        self.affected = affected
        self.uncited = uncited
        self.documentsOnly = documentsOnly
        self.diffStat = diffStat
        self.added = added
        self.modified = modified
        self.deleted = deleted
        self.neighbours = neighbours
        self.currentOverview = currentOverview
        self.documents = documents
    }

    public var currentSlugs: [String: Set<String>] {
        var slugs: [String: Set<String>] = ["subsystems": [], "flows": []]
        for key in documents.keys {
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            if parts.count == 2 { slugs[parts[0], default: []].insert(parts[1]) }
        }
        return slugs
    }

    /// Mirrors `run.py` `patch_inputs`: affected documents go in whole, the others as title and purpose line.
    public var affectedDocuments: [String] {
        if let affected { return affected.filter { documents[$0] != nil }.sorted() }
        let touched = added + modified + deleted + neighbours
        return documents.keys.sorted().filter { key in touched.contains { documents[key]?.contains($0) == true } }
    }

    public var promptFields: [String: String] {
        let keys = documents.keys.sorted()
        let affected = affectedDocuments
        let allText = keys.compactMap { documents[$0] }.joined(separator: "\n")
        let uncited = self.uncited ?? added.filter { !allText.contains($0) && !currentOverview.contains($0) }
        func firstMatch(_ pattern: String, in text: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return text[range].trimmingCharacters(in: .whitespaces)
        }
        let affectedText = affected.map { "#### \($0).md\n\n\(documents[$0] ?? "")" }.joined(separator: "\n\n")
        let others = keys.filter { !affected.contains($0) }.map { key -> String in
            let text = documents[key] ?? ""
            let title = firstMatch(#"^# (.+)$"#, in: text) ?? ""
            let purpose = firstMatch(#"^## PURPOSE\s*\n+(.+)$"#, in: text) ?? "(no purpose line)"
            return "- \(key): \(title): \(purpose)"
        }.joined(separator: "\n")
        func list(_ items: [String]) -> String { items.isEmpty ? "none" : items.joined(separator: ", ") }
        func bullets(_ items: [String]) -> String { items.isEmpty ? "none" : items.map { "- \($0)" }.joined(separator: "\n") }
        return [
            "diff_stat": diffStat.isEmpty ? "(no changes)" : diffStat,
            "added": list(added), "modified": list(modified), "deleted": list(deleted),
            "neighbours": bullets(neighbours), "uncited": bullets(uncited),
            "current_overview": currentOverview.isEmpty ? "(none)" : currentOverview,
            "affected_documents": affectedText.isEmpty ? "(none)" : affectedText,
            "other_documents": others.isEmpty ? "(none)" : others,
            "read_how": documentsOnly ? KnowledgeBasePrompt.readHowDocuments : KnowledgeBasePrompt.readHowCode,
        ]
    }
}

public struct KnowledgeBaseProgress: Sendable, Equatable {
    public enum Phase: String, Sendable { case reading, saving }
    public let phase: Phase
    public let steps: Int
}

public struct KnowledgeBaseRunRequest: Sendable {
    public var harness: HarnessID
    public var mode: KnowledgeBaseRunMode
    public var model: String?
    public var effort: String?
    public var repo: String
    /// WAL checkpointed. Required unless `mode` is `.documents`.
    public var graphDatabase: String?
    /// "" for the top folder; written to the run folder's `targets.txt`.
    public var targets: [String]
    public var documentListing: String?
    public var patch: KnowledgeBasePatchInput?
    public var boardID: UUID?
    /// The wall-clock cap also fires it.
    public var cancellation: ProcessRunner.CancelToken?
    /// Called from the reader thread.
    public var progress: (@Sendable (KnowledgeBaseProgress) -> Void)?
    /// Capped at 20 MB; `nil` keeps no trace.
    public var tracePath: URL?
    public var runsDirectory: URL?
    public var canvasGraph: URL?
    public var keepRunFolder: Bool
    /// Seconds.
    public var wallClockOverride: TimeInterval?
    /// Debugging: breaks the first answer's JSON so the repair pass runs.
    public var forceInvalidFirstAnswer: Bool

    public init(harness: HarnessID, mode: KnowledgeBaseRunMode, model: String?, effort: String? = nil, repo: String,
                graphDatabase: String?, targets: [String] = [""], documentListing: String? = nil,
                patch: KnowledgeBasePatchInput? = nil, boardID: UUID? = nil,
                cancellation: ProcessRunner.CancelToken? = nil,
                progress: (@Sendable (KnowledgeBaseProgress) -> Void)? = nil, tracePath: URL? = nil,
                runsDirectory: URL? = nil, canvasGraph: URL? = nil, keepRunFolder: Bool = false,
                wallClockOverride: TimeInterval? = nil, forceInvalidFirstAnswer: Bool = false) {
        self.harness = harness
        self.mode = mode
        self.model = model
        self.effort = effort
        self.repo = repo
        self.graphDatabase = graphDatabase
        self.targets = targets
        self.documentListing = documentListing
        self.patch = patch
        self.boardID = boardID
        self.cancellation = cancellation
        self.progress = progress
        self.tracePath = tracePath
        self.runsDirectory = runsDirectory
        self.canvasGraph = canvasGraph
        self.keepRunFolder = keepRunFolder
        self.wallClockOverride = wallClockOverride
        self.forceInvalidFirstAnswer = forceInvalidFirstAnswer
    }

    var caps: KnowledgeBaseCaps { KnowledgeBaseCaps.forMode(mode) }
    var usesCodeTools: Bool { mode != .documents && !(mode == .patch && patch?.documentsOnly == true) }
    var tools: KnowledgeBaseRunner.Tools { usesCodeTools ? .code : .documents }
    var modelFlag: String? { model.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 } }
}

public struct KnowledgeBaseRunStats: Sendable, Codable, Equatable {
    public var harness: String
    public var model: String?
    public var effort: String?
    public var mode: String
    /// Claude's `num_turns`; Codex counts its `turn.completed` events (one).
    public var turns: Int = 0
    public var toolCalls: Int = 0
    /// Claude's Bash is counted by its first two words.
    public var toolCallsByName: [String: Int] = [:]
    public var seconds: Double = 0
    /// Claude's `total_cost_usd`; Codex reports none.
    public var costUSD: Double?
    public var tokens: [String: Int] = [:]
    public var promptBytes: Int = 0
    public var answerBytes: Int = 0
    public var exitStatus: Int32?
    /// Utilization 0–1.
    public var rateLimit: [String: Double]?
    public var promptVersion: String = KnowledgeBasePrompt.version
    public var apiRetries: Int = 0
    /// `firstAttempt` says how the first one ended.
    public var retried: Bool = false
    public var firstAttempt: String?
    /// `repairOutcome` says how the repair ended.
    public var repaired: Bool = false
    public var repairOutcome: String?
    public var repairSeconds: Double?
}

public enum KnowledgeBaseRunOutcome: Sendable {
    case answer(KnowledgeBaseAnswer)
    /// No fallback to another agent; the knowledge base waits for this one.
    case waitsForAgent(String)
    /// The detail is the CLI's own text.
    case planLimit(String)
    case invalid([String])
    case failed(String)
    case timedOut(seconds: Double)
    case cancelled

    public var line: String {
        switch self {
        case let .answer(a): "answer: \(a.subsystems.count) subsystems, \(a.flows.count) flows"
        case let .waitsForAgent(name): "waits for \(name)"
        case let .planLimit(detail): "plan limit: \(detail)"
        case let .invalid(errors): "invalid answer: \(errors.prefix(5).joined(separator: "; "))"
        case let .failed(detail): "failed: \(detail)"
        case let .timedOut(seconds): "stopped after \(Int(seconds)) s"
        case .cancelled: "cancelled"
        }
    }
}

public struct KnowledgeBaseRunResult: Sendable {
    public let outcome: KnowledgeBaseRunOutcome
    public let stats: KnowledgeBaseRunStats
    public let answerText: String?
    public let soft: [String]
    public let prompt: String
    public var repairAnswerText: String?

    public var answer: KnowledgeBaseAnswer? {
        if case let .answer(a) = outcome { return a }
        return nil
    }

    /// For probes that seed a knowledge base without an agent run.
    public static func seeded(_ answer: KnowledgeBaseAnswer, request: KnowledgeBaseRunRequest) -> KnowledgeBaseRunResult {
        KnowledgeBaseRunResult(outcome: .answer(answer),
                               stats: KnowledgeBaseRunStats(harness: request.harness.rawValue,
                                                            mode: request.mode.rawValue),
                               answerText: nil, soft: [], prompt: "")
    }
}

public enum KnowledgeBaseRunner {
    public static let label = "knowledge base"
    /// Claude prints the whole answer (20–60 KB) as one event, so minutes of silence are normal;
    /// the wall clock is the real cap.
    static let idleTimeout: TimeInterval = 600
    static let traceCap = 20 * 1024 * 1024
    static let limitPhrases = ["usage limit", "rate limit", "rate_limit", "quota", "limit reached",
                               "too many requests", "hit your limit", "out of credits", "insufficient_quota"]

    enum Tools: Equatable { case code, documents, none }

    struct Job {
        let prompt: String
        let caps: KnowledgeBaseCaps
        let tools: Tools
        let isRepair: Bool
    }

    /// Blocking. An API timeout is retried once within the same wall clock; an invalid answer gets one
    /// no-tool repair run capped at 5 minutes, unless the run was stopped.
    public static func run(_ request: KnowledgeBaseRunRequest) -> KnowledgeBaseRunResult {
        let result = runAgent(request)
        guard case let .invalid(errors) = result.outcome, let broken = result.answerText,
              request.cancellation?.isCancelled != true else { return result }
        Trace.line("[canvas memory] knowledge base run: \(displayName(request.harness)) answer invalid (\(errors.prefix(3).joined(separator: "; "))); one repair run")
        let job = Job(prompt: KnowledgeBasePrompt.repair(errors: errors, broken: broken), caps: .repair, tools: .none,
                      isRepair: true)
        let repair = attemptResult(request, job: job, wallClock: request.wallClockOverride.map { min($0, KnowledgeBaseCaps.repair.wallClock) }
                                   ?? KnowledgeBaseCaps.repair.wallClock)
        var stats = result.stats
        stats.repaired = true
        stats.repairOutcome = repair.outcome.line
        stats.repairSeconds = repair.stats.seconds
        stats.seconds = ((stats.seconds + repair.stats.seconds) * 10).rounded() / 10
        if let cost = repair.stats.costUSD { stats.costUSD = (stats.costUSD ?? 0) + cost }
        let outcome: KnowledgeBaseRunOutcome = switch repair.outcome {
        case .answer, .planLimit, .cancelled, .waitsForAgent: repair.outcome
        case let .invalid(repairErrors): .invalid(repairErrors.map { "repair: \($0)" })
        default: .invalid(errors + ["repair: \(repair.outcome.line)"])
        }
        var combined = KnowledgeBaseRunResult(outcome: outcome, stats: stats,
                                              answerText: repair.answer != nil ? repair.answerText : result.answerText,
                                              soft: repair.answer != nil ? repair.soft : result.soft, prompt: result.prompt)
        combined.repairAnswerText = repair.answerText
        return combined
    }

    static func runAgent(_ request: KnowledgeBaseRunRequest) -> KnowledgeBaseRunResult {
        let cap = request.wallClockOverride ?? request.caps.wallClock
        let job = Job(prompt: prompt(for: request), caps: request.caps, tools: request.tools, isRepair: false)
        let started = Date()
        let first = attempt(request, job: job, wallClock: cap)
        guard first.retryable else { return first.result }
        let left = cap - Date().timeIntervalSince(started)
        guard left >= 120, request.cancellation?.isCancelled != true else { return first.result }
        Trace.line("[canvas memory] knowledge base run: API timed out (\(first.result.outcome.line)); one retry, \(Int(left)) s left")
        let second = attempt(request, job: job, wallClock: left)
        var stats = second.result.stats
        stats.retried = true
        stats.firstAttempt = first.result.outcome.line
        stats.seconds = ((first.result.stats.seconds + stats.seconds) * 10).rounded() / 10
        if let cost = first.result.stats.costUSD { stats.costUSD = (stats.costUSD ?? 0) + cost }
        stats.turns += first.result.stats.turns
        stats.toolCalls += first.result.stats.toolCalls
        let outcome: KnowledgeBaseRunOutcome = if case .timedOut = second.result.outcome { .timedOut(seconds: cap) }
            else { second.result.outcome }
        return KnowledgeBaseRunResult(outcome: outcome, stats: stats, answerText: second.result.answerText,
                                      soft: second.result.soft, prompt: second.result.prompt)
    }

    static func prompt(for request: KnowledgeBaseRunRequest) -> String {
        var fields: [String: String] = request.patch?.promptFields ?? [:]
        if let listing = request.documentListing { fields["listing"] = listing }
        return KnowledgeBasePrompt.render(mode: request.mode, harness: request.harness, repo: request.repo,
                                          fields: fields)
    }

    /// Includes Claude's `api_retry` events running out.
    static func isAPITimeout(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("request timed out") || t.contains("api_timeout_ms") || t.contains("api error")
            || t.contains("overloaded")
    }

    static func attempt(_ request: KnowledgeBaseRunRequest, job: Job,
                        wallClock: TimeInterval) -> (result: KnowledgeBaseRunResult, retryable: Bool) {
        let result = attemptResult(request, job: job, wallClock: wallClock)
        if case let .failed(detail) = result.outcome, request.harness == .claude,
           isAPITimeout(detail) || result.stats.apiRetries >= 10 {
            return (result, true)
        }
        return (result, false)
    }

    static func binary(for harness: HarnessID) -> String? {
        switch harness {
        case .claude:
            SessionDiscovery.candidateBinaries.first { FileManager.default.isExecutableFile(atPath: $0) }
        case .codex:
            CodexRunner.Options().resolvedBinary()
        case .cursor:
            CursorRunner.Options().resolvedBinary()
        case .opencode, .pi:
            LoginShellPath.find(harness.rawValue).flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        default:
            nil
        }
    }

    static func attemptResult(_ request: KnowledgeBaseRunRequest, job: Job,
                              wallClock: TimeInterval) -> KnowledgeBaseRunResult {
        var stats = KnowledgeBaseRunStats(harness: request.harness.rawValue, model: request.modelFlag,
                                          effort: request.effort, mode: job.isRepair ? "repair" : request.mode.rawValue)
        let prompt = job.prompt
        stats.promptBytes = prompt.utf8.count
        func done(_ outcome: KnowledgeBaseRunOutcome, answer: String? = nil, soft: [String] = []) -> KnowledgeBaseRunResult {
            KnowledgeBaseRunResult(outcome: outcome, stats: stats, answerText: answer, soft: soft, prompt: prompt)
        }

        guard [.claude, .codex, .cursor, .opencode, .pi].contains(request.harness) else {
            return done(.failed("\(request.harness.rawValue) has no knowledge base run"))
        }
        guard let binary = binary(for: request.harness) else { return done(.waitsForAgent(displayName(request.harness))) }

        let graphTool = request.canvasGraph ?? CanvasGraphBinary.url()
        if job.tools == .code {
            guard request.graphDatabase != nil else { return done(.failed("no code graph for a \(request.mode.rawValue) run")) }
            guard graphTool != nil else { return done(.failed("the CanvasGraph tool is missing")) }
        }

        let runDirectory = (request.runsDirectory ?? defaultRunsDirectory(repo: request.repo))
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { if !request.keepRunFolder { try? FileManager.default.removeItem(at: runDirectory) } }
        let folder: RunFolder
        do {
            folder = try RunFolder.make(at: runDirectory, request: request, tools: job.tools, graphTool: graphTool)
        } catch {
            return done(.failed("the run folder could not be written: \(error.localizedDescription)"))
        }

        let launch: Launch
        do {
            launch = try self.launch(request, job: job, folder: folder, graphTool: graphTool)
        } catch {
            return done(.failed("the run folder could not be written: \(error.localizedDescription)"))
        }
        let input: ProcessRunner.InputSource = switch request.harness {
        case .claude: .data(Data(prompt.utf8))
        case .codex: .data(Data((job.isRepair ? prompt : prompt + "\n\n" + PrivacyGuard.codexSentence + "\n").utf8))
        default: .devNull
        }
        let tracePath = job.isRepair
            ? request.tracePath.map { $0.deletingPathExtension().appendingPathExtension("repair.jsonl") }
            : request.tracePath
        let stream = Stream(harness: request.harness, progress: job.isRepair ? nil : request.progress,
                            trace: TraceFile(tracePath))

        let token = request.cancellation ?? ProcessRunner.CancelToken()
        // The wall clock cancels its own token, so a repair's cap never cancels the caller's token for good.
        let runToken = ProcessRunner.CancelToken()
        let timer = WallClock()
        let deadline = DispatchWorkItem { timer.fire(); runToken.cancel() }
        // Wall time, not uptime: `DispatchTime` stops while the Mac sleeps.
        DispatchQueue.global(qos: .utility).asyncAfter(wallDeadline: .now() + wallClock, execute: deadline)
        let relay = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        relay.schedule(deadline: .now(), repeating: .milliseconds(250))
        relay.setEventHandler { if token.isCancelled { runToken.cancel() } }
        relay.resume()
        let started = Date()
        let output: Result<ProcessRunner.Output, ProcessRunner.RunError>
        do {
            output = .success(try ProcessRunner.run(
                binary: binary, args: launch.args, idleTimeout: idleTimeout, readerGrace: 15, label: label,
                input: input,
                currentDirectory: URL(fileURLWithPath: request.repo, isDirectory: true),
                environmentOverrides: launch.environment, cancellation: runToken,
                onStdoutLine: { stream.feed($0) }, onStarted: { stream.started($0) }))
        } catch let error as ProcessRunner.RunError {
            output = .failure(error)
        } catch {
            output = .failure(.launchFailed(error.localizedDescription))
        }
        deadline.cancel()
        relay.cancel()
        stream.trace.close()
        stats.seconds = (Date().timeIntervalSince(started) * 10).rounded() / 10
        stream.fill(&stats)
        if case let .success(value) = output { stats.exitStatus = value.status }
        let stderr: String = if case let .success(value) = output {
            String(decoding: value.stderr.suffix(4_000), as: UTF8.self)
        } else { "" }

        // Read the answer whatever the stopped process's state.
        var answerText: String?
        switch request.harness {
        case .claude:
            answerText = stream.structuredAnswer
        case .codex:
            if let text = try? String(contentsOf: folder.answer, encoding: .utf8), !text.isEmpty { answerText = text }
        default:
            answerText = stream.answerText
        }
        if request.forceInvalidFirstAnswer, !job.isRepair, let text = answerText {
            answerText = corrupted(text)
        }
        stats.answerBytes = answerText?.utf8.count ?? 0

        if let text = answerText {
            let parsed = KnowledgeBaseAnswer.parse(text, mode: request.mode, currentSlugs: request.patch?.currentSlugs)
            if let answer = parsed.answer { return done(.answer(answer), answer: text, soft: parsed.soft) }
            // A short non-JSON reply naming a limit is the plan limit, not a broken answer to repair.
            if request.harness != .claude, request.harness != .codex,
               let limit = stream.errorLimit ?? limitText(text) {
                return done(.planLimit(limit), answer: text)
            }
            if timer.fired { return done(.timedOut(seconds: wallClock), answer: text) }
            if token.isCancelled { return done(.cancelled, answer: text) }
            return done(.invalid(parsed.errors), answer: text, soft: parsed.soft)
        }
        if timer.fired { return done(.timedOut(seconds: wallClock)) }
        if token.isCancelled { return done(.cancelled) }
        if let limit = stream.planLimit(stderr: stderr) { return done(.planLimit(limit)) }
        if let error = stream.error { return done(.failed(error)) }
        switch output {
        case let .failure(error):
            return done(.failed(error.localizedDescription))
        case let .success(value):
            let tail = stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(500)
            return done(.failed("the agent exited \(value.status) with no answer\(tail.isEmpty ? "" : ": \(tail)")"))
        }
    }

    /// Under 600 bytes.
    static func limitText(_ text: String) -> String? {
        guard text.utf8.count < 600 else { return nil }
        let lower = text.lowercased()
        guard ArchivistAgentCLI.isPlanLimit(text) || limitPhrases.contains(where: lower.contains) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Drops the last `}` and renames `l1`, so it neither parses nor matches the schema.
    static func corrupted(_ text: String) -> String {
        var broken = text.replacingOccurrences(of: "\"l1\"", with: "\"summary_l1\"")
        if let close = broken.lastIndex(of: "}") { broken.remove(at: close) }
        return broken
    }

    static func displayName(_ harness: HarnessID) -> String {
        switch harness {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .opencode: "OpenCode"
        case .pi: "Pi"
        default: harness.rawValue
        }
    }

    public static func defaultRunsDirectory(repo: String) -> URL {
        let path = URL(fileURLWithPath: repo).standardizedFileURL.path
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in path.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return SupportDirectories.supportDirectory.appendingPathComponent("kb-runs", isDirectory: true)
            .appendingPathComponent("\(name)-\(String(hash, radix: 16).prefix(10))", isDirectory: true)
    }

    // MARK: - Recipes

    struct Launch {
        let args: [String]
        let environment: [String: String]
    }

    static func basePath(_ folder: RunFolder) -> String {
        let path = AgentEnvironment.overrides()["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        return folder.bin.path + ":" + path
    }

    static func launch(_ request: KnowledgeBaseRunRequest, job: Job, folder: RunFolder,
                       graphTool: URL?) throws -> Launch {
        switch request.harness {
        case .claude: claudeLaunch(request, job: job, folder: folder, graphTool: graphTool)
        case .codex: codexLaunch(request, folder: folder)
        case .cursor: try cursorLaunch(request, job: job, folder: folder)
        case .opencode: try openCodeLaunch(request, job: job, folder: folder)
        default: piLaunch(request, job: job, folder: folder)
        }
    }

    static func claudeLaunch(_ request: KnowledgeBaseRunRequest, job: Job, folder: RunFolder, graphTool: URL?) -> Launch {
        var args = ["-p"]
        if let model = request.modelFlag { args += ["--model", model] }
        if let effort = request.effort, !job.isRepair { args += ["--effort", effort] }
        args += ["--output-format", "stream-json", "--verbose", "--setting-sources", "", "--strict-mcp-config",
                 "--no-session-persistence", "--max-turns", String(job.caps.turns),
                 "--permission-mode", "dontAsk"]
        switch job.tools {
        case .none:
            args += ["--tools", ""]
        case .code, .documents:
            // With the graph, the gate lets Bash run only one `graph` call.
            let privacy = PrivacyGuard.command(label: label, board: request.boardID)
            let gate = job.tools == .code ? graphTool.map { shellQuoted($0.path) + " gate" } : nil
            if gate != nil || privacy != nil {
                args += ["--settings", NoServeHook.claudeSettingsJSON(scriptPath: gate, privacyGuardCommand: privacy)]
            }
            if job.tools == .code {
                args += ["--tools", "Read,Grep,Glob,Bash",
                         "--allowedTools", "Read", "Grep", "Glob", "Bash(graph *)", "Bash(graph * '*')",
                         #"Bash(graph * "*")"#]
            } else {
                args += ["--tools", "Read,Grep,Glob", "--allowedTools", "Read", "Grep", "Glob"]
            }
        }
        args += ["--json-schema", KnowledgeBasePrompt.schema]
        return Launch(args: args, environment: ["PATH": basePath(folder), "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1",
                                                "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1"])
    }

    static func codexLaunch(_ request: KnowledgeBaseRunRequest, folder: RunFolder) -> Launch {
        var args = ["exec", "-C", request.repo, "--skip-git-repo-check", "--ephemeral", "--ignore-user-config",
                    "--ignore-rules", "-s", "read-only", "-c", #"approval_policy="never""#]
        if let model = request.modelFlag { args += ["-m", model] }
        if let effort = request.effort { args += ["-c", "model_reasoning_effort=\"\(effort)\""] }
        args += ["--json", "--output-schema", folder.schema.path, "-o", folder.answer.path, "-"]
        return Launch(args: args, environment: ["PATH": basePath(folder)])
    }

    /// The prompt is the last argument.
    static func cursorLaunch(_ request: KnowledgeBaseRunRequest, job: Job, folder: RunFolder) throws -> Launch {
        let configDirectory = folder.root.appendingPathComponent("cursor", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let allow: [String] = switch job.tools {
        case .code: ["Shell(graph)", "Read(**)"]
        case .documents: ["Read(**)"]
        case .none: []
        }
        let config: [String: Any] = ["version": 1, "approvalMode": "allowlist", "sandbox": ["mode": "disabled"],
                                     "permissions": ["allow": allow, "deny": ["Write(**)", "Mcp(*:*)"]]]
        try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])
            .write(to: configDirectory.appendingPathComponent("cli-config.json"))
        var args = ["-p", "--output-format", "stream-json", "--trust", "--workspace", request.repo]
        if let model = request.modelFlag { args += ["--model", model] }
        args.append(job.prompt)
        return Launch(args: args, environment: ["PATH": basePath(folder), "CURSOR_CONFIG_DIR": configDirectory.path])
    }

    /// `steps` forces a final text answer.
    static func openCodeLaunch(_ request: KnowledgeBaseRunRequest, job: Job, folder: RunFolder) throws -> Launch {
        let xdg = folder.root.appendingPathComponent("xdg", isDirectory: true)
        try FileManager.default.createDirectory(at: xdg, withIntermediateDirectories: true)
        var permission: [String: Any] = [:]
        for key in ["edit", "webfetch", "websearch", "task", "skill", "todowrite", "question", "doom_loop",
                    "external_directory"] { permission[key] = "deny" }
        for key in ["read", "grep", "glob", "list"] { permission[key] = job.tools == .none ? "deny" : "allow" }
        permission["bash"] = job.tools == .code
            ? ["*": "deny", "graph": "allow", "graph *": "allow"] : ["*": "deny"]
        let config: [String: Any] = [
            "$schema": "https://opencode.ai/config.json",
            "agent": ["kb": ["mode": "primary", "description": "Knowledge base writer", "steps": job.caps.steps,
                             "permission": permission]],
        ]
        let content = String(decoding: try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
                             as: UTF8.self)
        var args = ["run", "--pure", "--format", "json", "--dir", request.repo, "--agent", "kb"]
        if let model = request.modelFlag { args += ["-m", model] }
        if let effort = request.effort, !job.isRepair { args += ["--variant", effort] }
        args.append(job.prompt)
        return Launch(args: args, environment: [
            "PATH": basePath(folder), "XDG_CONFIG_HOME": xdg.path, "OPENCODE_DISABLE_CLAUDE_CODE": "1",
            "OPENCODE_DISABLE_EXTERNAL_SKILLS": "1", "OPENCODE_DISABLE_PROJECT_CONFIG": "1",
            "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_CONFIG_CONTENT": content,
        ])
    }

    /// Stdin must be /dev/null.
    static func piLaunch(_ request: KnowledgeBaseRunRequest, job: Job, folder: RunFolder) -> Launch {
        var args = ["--print", "--mode", "json", "--no-session", "--no-extensions", "--no-skills",
                    "--no-prompt-templates", "--no-context-files"]
        var environment = ["PATH": basePath(folder), "KB_MAX_TURNS": String(job.caps.turns)]
        switch job.tools {
        case .code:
            args += ["-e", folder.piExtension.path, "--tools", "read,grep,find,ls,graph"]
            environment["GRAPH_BIN"] = folder.bin.appendingPathComponent("graph").path
        case .documents:
            args += ["--tools", "read,grep,find,ls"]
        case .none:
            args += ["--no-tools"]
        }
        if let model = request.modelFlag { args += ["--model", model] }
        if let effort = request.effort, !job.isRepair { args += ["--thinking", effort] }
        args.append(job.prompt)
        return Launch(args: args, environment: environment)
    }

    /// Mirrors `internal/evals/kb-oneshot/kb-graph.ts`.
    static let piExtensionSource = #"""
        import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
        import { Type } from "typebox";

        const MAX_TURNS = Number(process.env.KB_MAX_TURNS ?? "120");

        export default function (pi: ExtensionAPI) {
          pi.registerTool({
            name: "graph",
            label: "Code graph",
            description: "Query the read-only code graph. args is the argv after `graph`, e.g. [\"brief\", \"src\"].",
            parameters: Type.Object({ args: Type.Array(Type.String(), { description: "graph subcommand and arguments" }) }),
            async execute(_id, params, signal) {
              const r = await pi.exec(process.env.GRAPH_BIN ?? "graph", params.args, { timeout: 60_000, signal });
              const text = (r.stdout ?? "") + (r.code ? `\n[exit ${r.code}] ${r.stderr ?? ""}` : "");
              return { content: [{ type: "text", text: text.slice(0, 60_000) }], details: { code: r.code } };
            },
          });
          let turns = 0;
          pi.on("turn_end", (_e, ctx) => { if (++turns >= MAX_TURNS) ctx.abort(); });
        }

        """#

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    // MARK: - Run folder

    struct RunFolder {
        let root: URL
        var bin: URL { root.appendingPathComponent("bin", isDirectory: true) }
        var schema: URL { root.appendingPathComponent("schema.json") }
        var answer: URL { root.appendingPathComponent("answer.json") }
        var targets: URL { root.appendingPathComponent("targets.txt") }
        var piExtension: URL { root.appendingPathComponent("kb-graph.ts") }

        static func make(at root: URL, request: KnowledgeBaseRunRequest, tools: Tools,
                         graphTool: URL?) throws -> RunFolder {
            let folder = RunFolder(root: root)
            let fm = FileManager.default
            try fm.createDirectory(at: folder.bin, withIntermediateDirectories: true)
            try KnowledgeBasePrompt.schema.write(to: folder.schema, atomically: true, encoding: .utf8)
            if tools == .code, let graphTool, let database = request.graphDatabase {
                let lines = request.targets.map { $0.isEmpty ? "." : $0 }
                try (lines.joined(separator: "\n") + "\n").write(to: folder.targets, atomically: true, encoding: .utf8)
                let repo = URL(fileURLWithPath: request.repo).standardizedFileURL.path
                let db = URL(fileURLWithPath: database).standardizedFileURL.path
                let script = "#!/bin/sh\nexec \(shellQuoted(graphTool.path)) --db \(shellQuoted(db)) "
                    + "--repo \(shellQuoted(repo)) --targets \(shellQuoted(folder.targets.path)) \"$@\"\n"
                let wrapper = folder.bin.appendingPathComponent("graph")
                try script.write(to: wrapper, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
                if request.harness == .pi {
                    try KnowledgeBaseRunner.piExtensionSource.write(to: folder.piExtension, atomically: true,
                                                                    encoding: .utf8)
                }
            }
            return folder
        }
    }

    // MARK: - Wall clock

    final class WallClock: @unchecked Sendable {
        private let lock = NSLock()
        private var didFire = false
        func fire() { lock.lock(); didFire = true; lock.unlock() }
        var fired: Bool { lock.lock(); defer { lock.unlock() }; return didFire }
    }

    // MARK: - Trace

    final class TraceFile: @unchecked Sendable {
        private let lock = NSLock()
        private var handle: FileHandle?
        private var written = 0

        init(_ url: URL?) {
            guard let url else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
        }

        func write(_ line: String) {
            lock.lock(); defer { lock.unlock() }
            guard let handle, written < KnowledgeBaseRunner.traceCap else { return }
            let data = Data((line + "\n").utf8)
            written += data.count
            try? handle.write(contentsOf: data)
        }

        func close() {
            lock.lock(); defer { lock.unlock() }
            try? handle?.close()
            handle = nil
        }
    }

    // MARK: - Stream

    final class Stream: @unchecked Sendable {
        let harness: HarnessID
        let progress: (@Sendable (KnowledgeBaseProgress) -> Void)?
        let trace: TraceFile
        private let lock = NSLock()
        private var process: Process?
        private var toolCalls: [String: Int] = [:]
        private var turns = 0
        private var cost: Double?
        private var tokens: [String: Int] = [:]
        private var rateLimit: [String: Double]?
        private var limited: String?
        private var lastError: String?
        private var structured: String?
        private var resultText: String?
        private var lastText: String?
        private var apiRetries = 0

        init(harness: HarnessID, progress: (@Sendable (KnowledgeBaseProgress) -> Void)?, trace: TraceFile) {
            self.harness = harness
            self.progress = progress
            self.trace = trace
        }

        func started(_ p: Process) { lock.lock(); process = p; lock.unlock() }

        var structuredAnswer: String? { lock.lock(); defer { lock.unlock() }; return structured }
        /// Cursor's result text, OpenCode's last text part, Pi's last assistant text.
        var answerText: String? { lock.lock(); defer { lock.unlock() }; return lastText }
        var error: String? { lock.lock(); defer { lock.unlock() }; return lastError }
        var errorLimit: String? {
            lock.lock(); defer { lock.unlock() }
            if let limited { return limited }
            guard let lastError else { return nil }
            let lower = lastError.lowercased()
            guard ArchivistAgentCLI.isPlanLimit(lastError)
                || KnowledgeBaseRunner.limitPhrases.contains(where: lower.contains) else { return nil }
            return String(lastError.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))
        }

        func fill(_ stats: inout KnowledgeBaseRunStats) {
            lock.lock(); defer { lock.unlock() }
            stats.turns = turns
            stats.toolCalls = toolCalls.values.reduce(0, +)
            stats.toolCallsByName = toolCalls
            stats.costUSD = cost
            stats.tokens = tokens
            stats.rateLimit = rateLimit
            stats.apiRetries = apiRetries
        }

        func planLimit(stderr: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            if let limited { return limited }
            for text in [lastError, resultText, stderr].compactMap({ $0 }) {
                let lower = text.lowercased()
                if ArchivistAgentCLI.isPlanLimit(text) || KnowledgeBaseRunner.limitPhrases.contains(where: lower.contains) {
                    return String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))
                }
            }
            return nil
        }

        func feed(_ line: String) {
            trace.write(line)
            guard line.hasPrefix("{"), let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { return }
            var report: KnowledgeBaseProgress?
            var stop: Process?
            lock.lock()
            if harness == .claude {
                switch type {
                case "assistant":
                    let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                    for block in content where block["type"] as? String == "tool_use" {
                        var name = block["name"] as? String ?? "tool"
                        if name == "Bash" {
                            let command = (block["input"] as? [String: Any])?["command"] as? String ?? ""
                            name = "Bash " + command.split(separator: " ").prefix(2).joined(separator: " ")
                        }
                        toolCalls[name, default: 0] += 1
                        report = KnowledgeBaseProgress(phase: name == "StructuredOutput" ? .saving : .reading,
                                                       steps: toolCalls.values.reduce(0, +))
                    }
                case "system":
                    if event["subtype"] as? String == "api_retry" { apiRetries += 1 }
                case "rate_limit_event":
                    let info = event["rate_limit_info"] as? [String: Any] ?? [:]
                    var windows: [String: Double] = [:]
                    for (key, value) in info["unifiedWindows"] as? [String: Any] ?? [:] {
                        if let u = (value as? [String: Any])?["utilization"] as? Double { windows[key] = u }
                    }
                    rateLimit = windows
                    if let status = info["status"] as? String, status != "allowed", status != "allowed_warning" {
                        limited = "the plan's rate limit status is \(status)"
                    }
                case "result":
                    turns = event["num_turns"] as? Int ?? turns
                    cost = event["total_cost_usd"] as? Double
                    for (key, value) in event["usage"] as? [String: Any] ?? [:] {
                        if let n = value as? Int { tokens[key] = n }
                    }
                    resultText = event["result"] as? String
                    if let structuredOutput = event["structured_output"],
                       JSONSerialization.isValidJSONObject(structuredOutput),
                       let data = try? JSONSerialization.data(withJSONObject: structuredOutput) {
                        structured = String(decoding: data, as: UTF8.self)
                    }
                    if event["is_error"] as? Bool == true {
                        let subtype = event["subtype"] as? String ?? "error"
                        lastError = "\(subtype): \(String((resultText ?? "").prefix(500)))"
                    }
                    report = KnowledgeBaseProgress(phase: .saving, steps: toolCalls.values.reduce(0, +))
                    // The CLI sometimes prints the result line and never exits.
                    stop = process
                default:
                    break
                }
            } else if harness == .cursor {
                (report, stop) = feedCursor(type, event)
            } else if harness == .opencode {
                report = feedOpenCode(type, event, line: line)
            } else if harness == .pi {
                report = feedPi(type, event)
            } else {
                let item = event["item"] as? [String: Any] ?? [:]
                switch type {
                case "item.started":
                    let kind = item["type"] as? String ?? ""
                    if ["command_execution", "mcp_tool_call", "web_search", "file_change"].contains(kind) {
                        let command = (item["command"] as? String) ?? kind
                        let name = String(command.split(separator: " ").prefix(3).joined(separator: " ").prefix(60))
                        toolCalls[name, default: 0] += 1
                        report = KnowledgeBaseProgress(phase: .reading, steps: toolCalls.values.reduce(0, +))
                    }
                case "item.completed":
                    if item["type"] as? String == "agent_message" {
                        report = KnowledgeBaseProgress(phase: .saving, steps: toolCalls.values.reduce(0, +))
                    }
                case "turn.completed":
                    turns += 1
                    for (key, value) in event["usage"] as? [String: Any] ?? [:] {
                        if let n = value as? Int { tokens[key, default: 0] += n }
                    }
                case "error", "turn.failed":
                    let detail = (event["message"] as? String)
                        ?? ((event["error"] as? [String: Any])?["message"] as? String)
                        ?? String(line.prefix(800))
                    lastError = detail
                default:
                    break
                }
            }
            lock.unlock()
            if let report { progress?(report) }
            if let stop, stop.isRunning {
                if harness == .cursor {
                    // Cursor sometimes lingers after its result line.
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                        if stop.isRunning { stop.terminate() }
                    }
                } else {
                    stop.terminate()
                }
            }
        }

        private var steps: Int { toolCalls.values.reduce(0, +) }

        private func count(_ name: String) -> KnowledgeBaseProgress {
            toolCalls[String(name.prefix(60)), default: 0] += 1
            return KnowledgeBaseProgress(phase: .reading, steps: steps)
        }

        private func addTokens(_ usage: Any?) {
            for (key, value) in usage as? [String: Any] ?? [:] {
                if let n = value as? Int { tokens[key, default: 0] += n }
            }
        }

        /// Called with the lock held.
        private func feedCursor(_ type: String, _ event: [String: Any]) -> (KnowledgeBaseProgress?, Process?) {
            switch type {
            case "tool_call" where event["subtype"] as? String == "started":
                let call = event["tool_call"] as? [String: Any] ?? [:]
                // The call's own key ends in "ToolCall"; others (hook contexts) ride along.
                guard let key = call.keys.sorted().first(where: { $0.hasSuffix("ToolCall") }) ?? call.keys.sorted().first
                else { return (count("tool"), nil) }
                var name = key.replacingOccurrences(of: "ToolCall", with: "")
                if key == "shellToolCall" {
                    let command = ((call[key] as? [String: Any])?["args"] as? [String: Any])?["command"] as? String ?? ""
                    name = "shell " + command.split(separator: " ").prefix(2).joined(separator: " ")
                }
                return (count(name), nil)
            case "assistant":
                turns += 1
            case "result":
                lastText = event["result"] as? String
                addTokens(event["usage"])
                if event["is_error"] as? Bool == true {
                    lastError = String((lastText ?? "error").prefix(800))
                    resultText = lastText
                }
                return (KnowledgeBaseProgress(phase: .saving, steps: steps), process)
            default:
                break
            }
            return (nil, nil)
        }

        private func feedOpenCode(_ type: String, _ event: [String: Any], line: String) -> KnowledgeBaseProgress? {
            let part = event["part"] as? [String: Any] ?? [:]
            switch type {
            case "text":
                if let text = part["text"] as? String, !text.isEmpty { lastText = text }
            case "tool_use":
                var name = part["tool"] as? String ?? "tool"
                if name == "bash" {
                    let command = ((part["state"] as? [String: Any])?["input"] as? [String: Any])?["command"] as? String ?? ""
                    name = "bash " + command.split(separator: " ").prefix(2).joined(separator: " ")
                }
                return count(name)
            case "step_start":
                turns += 1
            case "step_finish":
                if let c = (part["cost"] as? NSNumber)?.doubleValue { cost = (cost ?? 0) + c }
                addTokens(part["tokens"])
            case "error":
                let error = event["error"]
                if let error, JSONSerialization.isValidJSONObject(error),
                   let data = try? JSONSerialization.data(withJSONObject: error) {
                    lastError = String(String(decoding: data, as: UTF8.self).prefix(800))
                } else {
                    lastError = String(line.prefix(800))
                }
            default:
                break
            }
            return nil
        }

        private func feedPi(_ type: String, _ event: [String: Any]) -> KnowledgeBaseProgress? {
            switch type {
            case "tool_execution_start":
                var name = event["toolName"] as? String ?? "tool"
                if name == "graph", let first = ((event["args"] as? [String: Any])?["args"] as? [String])?.first {
                    name = "graph " + first
                }
                return count(name)
            case "turn_end":
                turns += 1
            case "message_end":
                let message = event["message"] as? [String: Any] ?? [:]
                guard message["role"] as? String == "assistant" else { break }
                let blocks = message["content"] as? [[String: Any]] ?? []
                let text = blocks.filter { $0["type"] as? String == "text" }
                    .compactMap { $0["text"] as? String }.joined(separator: "\n")
                let usage = message["usage"] as? [String: Any] ?? [:]
                for key in ["input", "output", "cacheRead", "cacheWrite"] {
                    if let n = usage[key] as? Int { tokens[key, default: 0] += n }
                }
                if let c = ((usage["cost"] as? [String: Any])?["total"] as? NSNumber)?.doubleValue {
                    cost = (cost ?? 0) + c
                }
                if message["stopReason"] as? String == "error" {
                    lastError = message["errorMessage"] as? String ?? "Pi model error"
                }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lastText = text }
            default:
                break
            }
            return nil
        }
    }
}
