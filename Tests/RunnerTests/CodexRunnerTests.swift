import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Work

// A different binary with a better return channel — `-o <file>` holds the last message, so stdout is never
// parsed — and no Stop hook, so completion is process exit.

/// A `codex` stand-in: drains stdin (into `captureFile` if given), finds `-o <path>` in its own argv, writes
/// `lastMessage` there, exits `status`.
private func fakeCodex(lastMessage: String, status: Int32 = 0, captureFile: String? = nil,
                       sleepSeconds: Int = 0, streamLines: [String] = [],
                       paceSeconds: Double = 0) throws -> String {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-codex-\(UUID()).sh").path
    let capture = captureFile.map { "cat > '\($0)'" } ?? "cat > /dev/null"
    let sleep = sleepSeconds > 0 ? "sleep \(sleepSeconds)\n" : ""
    let pace = paceSeconds > 0 ? "sleep \(paceSeconds)\n" : ""
    let emit = streamLines.map { "printf '%s\\n' '\($0)'\n" + pace }.joined()
    let script = """
    #!/bin/sh
    \(capture)
    \(sleep)\(emit)out=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then out="$2"; fi
      shift
    done
    if [ -n "$out" ]; then printf '%s' '\(lastMessage)' > "$out"; fi
    exit \(status)

    """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

private let answerJSON = #"{"spoken":"PELICAN","detail":"Creating probe.txt was denied."}"#

/// One `item.started` line in the captured `codex exec --json` shape. Double-quoted inside the wrapper on
/// purpose: the fixture below emits it from a single-quoted `printf`, so an apostrophe here would end the
/// shell string rather than reaching the runner.
private let runningLine = #"{"type":"item.started","item":{"id":"item_2","type":"command_execution","command":"/bin/bash -lc \"ls -la\"","status":"in_progress"}}"#

private final class ActivityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    func accept(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
}

private final class RawEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [AgentStreamEvent] = []
    func accept(_ event: AgentStreamEvent) { lock.lock(); _events.append(event); lock.unlock() }
    var events: [AgentStreamEvent] { lock.lock(); defer { lock.unlock() }; return _events }
}

extension ProcessGlobalStateTests {

@Suite(.serialized)
struct CodexRunnerTests {
    private let runID = UUID()

    private func request() -> LookupRequest {
        LookupRequest(runID: runID, brief: "what is the codeword?",
                             cwd: FileManager.default.temporaryDirectory.path,
                             parentSessionID: "a-claude-session-codex-cannot-fork", verb: .codex)
    }

    @Test("live web search precedes exec; the run is in the cwd with a schema file and prompt on stdin — no sandbox flag; codex's own config governs")
    func arguments() {
        let paths = CodexRunner.Paths(schema: "/tmp/schema.json", output: "/tmp/out.json")
        let args = CodexRunner.arguments(for: request(), paths: paths, options: CodexRunner.Options())
        #expect(args.prefix(2) == ["--search", "exec"],
                "--search is global; after exec the Codex CLI rejects it")
        #expect(!args.contains("-s") && !args.contains("--sandbox"), "the sandbox is the user's codex setting, not Canvas's")
        #expect(args.contains("-C") && args.contains(FileManager.default.temporaryDirectory.path))
        #expect(args.contains("--output-schema") && args.contains("/tmp/schema.json"))
        #expect(args.contains("-o") && args.contains("/tmp/out.json"))
        #expect(args.contains("--json"), "the run narrates itself line by line so the pane can show it working")
        #expect(args.last == "-", "the prompt is read from stdin")
        #expect(!args.contains("-m"),
                "the pin moved to VoiceTuningSettings.defaultCodexLookupModel — the coordinator supplies it per run")
        #expect(!args.contains { $0.hasPrefix("model_reasoning_effort=") }, "no reasoning effort is sent unless one was chosen")
        #expect(!args.contains("resume") && !args.contains("fork"), "a Claude session cannot be forked by Codex; it starts cold")
    }

    @Test("a busy board's private Codex fork inherits history and retains selected sandbox")
    func forksBusyCodexThread() {
        let request = LookupRequest(runID: runID, brief: "parallel task", cwd: "/tmp",
            parentSessionID: "claude-parent", forkSessionID: "busy-codex-thread", verb: .codex)
        var options = CodexRunner.Options()
        options.sandbox = "workspace-write"
        let args = CodexRunner.arguments(for: request, paths: .init(schema: "s", output: "o"), options: options)
        #expect(args.starts(with: ["--search", "exec", "-c", "approval_policy=\"on-request\"",
            "-c", "approvals_reviewer=\"auto_review\"", "fork", "busy-codex-thread"]))
        #expect(!args.contains("resume") && !args.contains("claude-parent"))
        #expect(!args.contains("-C") && !args.contains("-s"))
        #expect(args.contains("sandbox_mode=\"workspace-write\""))
        #expect(args.contains("--output-schema") && args.contains("--json") && args.last == "-")
        #expect(!CodexRunner.prompt(for: request).contains("start cold"))
    }

    @Test("image blocks in the brief are attached with -i")
    func imagesAttached() throws {
        try Data([0x89, 0x50]).write(to: URL(fileURLWithPath: "/tmp/a.png"))
        let request = LookupRequest(runID: UUID(), brief: "## Task\n\nLook.\n\n![](/tmp/a.png)", cwd: "/repo", parentSessionID: nil)
        let args = CodexRunner.arguments(for: request, paths: .init(schema: "/s", output: "/o"), options: .init())
        let i = args.firstIndex(of: "-i")
        #expect(i != nil && args[i! + 1] == "/tmp/a.png")
        let at = try #require(i)
        #expect(args.last == "-", "-i takes several values, so the stdin marker must not follow the paths")
        #expect(args[at + 2].hasPrefix("-") && args[at + 2] != "-")
    }

    @Test("only image paths that exist on disk are attached")
    func missingImagesSkipped() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Application Support")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let real = dir.appendingPathComponent("a.png")
        try Data([0x89, 0x50]).write(to: real)
        let missing = dir.appendingPathComponent("missing.png").path
        let request = LookupRequest(runID: UUID(), brief: "Look.\n\n![](\(real.path))\n\n![](\(missing))",
                                    cwd: "/repo", parentSessionID: nil)
        let args = CodexRunner.arguments(for: request, paths: .init(schema: "/s", output: "/o"), options: .init())
        #expect(args.filter { $0 == "-i" }.count == 1)
        #expect(args.contains(real.path) && !args.contains(missing))
    }

    @Test("an explicit model is the one that ships")
    func modelFlag() {
        var options = CodexRunner.Options()
        options.model = "gpt-5-codex"
        let args = CodexRunner.arguments(for: request(), paths: .init(schema: "s", output: "o"), options: options)
        #expect(args.contains("-m") && args.contains("gpt-5-codex"))
    }

    @Test("a board's known Codex thread is resumed rather than starting a new lookup session")
    func resumesBoardCodexThread() {
        let continued = LookupRequest(
            runID: runID, brief: "what did you find next?",
            cwd: FileManager.default.temporaryDirectory.path, parentSessionID: nil,
            resumeID: "thread-on-this-board", verb: .codex
        )
        var options = CodexRunner.Options()
        options.sandbox = "read-only"
        let args = CodexRunner.arguments(for: continued, paths: .init(schema: "s", output: "o"), options: options)
        #expect(args.starts(with: ["--search", "exec", "-c", "approval_policy=\"on-request\"",
                                         "-c", "approvals_reviewer=\"auto_review\"", "resume", "thread-on-this-board"]),
                "approval overrides must be exec options before resume")
        #expect(!args.contains("-C") && !args.contains("-s"))
        #expect(args.contains("sandbox_mode=\"read-only\""))
    }

    /// Codex has resumed a board's thread, but the prompt kept 's cold role statement, so a resumed run was
    /// told "You start cold each time." inside the very thread that held its earlier work.
    @Test("a resumed Codex thread is not told it starts cold; a fresh run still is")
    func resumedPromptDoesNotClaimAColdStart() {
        let continued = LookupRequest(
            runID: runID, brief: "what did you find next?",
            cwd: FileManager.default.temporaryDirectory.path, parentSessionID: nil,
            resumeID: "thread-on-this-board", verb: .codex
        )
        let resumed = CodexRunner.prompt(for: continued)
        #expect(!resumed.contains("start cold"), "a resumed thread is not a cold start")
        #expect(resumed.hasPrefix(LookupRunner.roleStatement))

        let fresh = CodexRunner.prompt(for: request())
        #expect(fresh.contains("start cold"))
        #expect(fresh.hasPrefix(CodexRunner.coldRoleStatement))
    }

    // MARK: - Reasoning effort and sandbox

    /// Codex has no `--effort`: reasoning effort is a config override, and the quoting shape is the one
    /// `sandbox_mode` takes — verified against codex 0.153.2.
    @Test("a chosen effort ships as a model_reasoning_effort config override")
    func effortFlag() {
        var options = CodexRunner.Options()
        options.model = ModelCatalog.ID.gpt56Terra
        options.effort = "xhigh"
        let args = CodexRunner.arguments(for: request(), paths: .init(schema: "s", output: "o"), options: options)
        guard let index = args.firstIndex(of: "model_reasoning_effort=\"xhigh\"") else {
            Issue.record("expected chosen effort in \(args)"); return
        }
        #expect(index > 0 && args[index - 1] == "-c")
        #expect(args.contains("approval_policy=\"on-request\""))
        #expect(args.contains("approvals_reviewer=\"auto_review\""))
    }

    @Test("the final argv translates a legacy minimal effort for Terra")
    func legacyMinimalEffort() {
        var options = CodexRunner.Options(model: ModelCatalog.ID.gpt56Terra)
        options.effort = "minimal"
        let args = CodexRunner.arguments(for: request(), paths: .init(schema: "s", output: "o"),
                                         options: options)
        #expect(args.contains("model_reasoning_effort=\"none\""))
        #expect(!args.contains("model_reasoning_effort=\"minimal\""))
    }

    /// This is the same thing chosen deliberately, which is a different fact and needs its own flag.
    @Test("a chosen sandbox ships as -s")
    func sandboxFlag() {
        var options = CodexRunner.Options()
        options.sandbox = "read-only"
        let args = CodexRunner.arguments(for: request(), paths: .init(schema: "s", output: "o"), options: options)
        guard let index = args.firstIndex(of: "-s") else {
            Issue.record("expected -s in \(args)"); return
        }
        #expect(args[index + 1] == "read-only")
    }

    @Test("automatic review preserves explicit and inherited sandboxes", arguments: ["default", "workspace-write", "read-only", "danger-full-access"])
    func compatibleApprovalSandbox(sandbox: String) {
        for resumed in [false, true] {
            let req = LookupRequest(runID: runID, brief: "brief", cwd: "/tmp", parentSessionID: nil,
                                           resumeID: resumed ? "thread" : nil, verb: .codex)
            let args = CodexRunner.arguments(for: req, paths: .init(schema: "s", output: "o"),
                                             options: .init(sandbox: sandbox == "default" ? nil : sandbox))
            #expect(!args.contains("--approve-for-me"))
            #expect(!args.contains("--dangerously-bypass-approvals-and-sandbox"))
            #expect(args.contains("approval_policy=\"on-request\""))
            #expect(args.contains("approvals_reviewer=\"auto_review\""))
            if sandbox == "default" {
                #expect(!args.contains("-s"))
                #expect(!args.contains { $0.hasPrefix("sandbox_mode=") })
            } else if resumed {
                #expect(args.contains("sandbox_mode=\"\(sandbox)\""))
                #expect(!args.contains("-s"))
            } else {
                guard let index = args.firstIndex(of: "-s") else {
                    Issue.record("missing selected sandbox"); continue
                }
                #expect(args[index + 1] == sandbox)
            }
        }
    }

    // MARK: - Facts and terms

    /// The same two optional fields the Claude runner asks for, from the same logical schema — `CodexRunner`
    /// writes a strict, nullable projection of `LookupRunner.schemaJSON` to `--output-schema`, so there is
    /// still one shape to keep in step without violating the Responses API contract.
    @Test("the codex prompt names facts and terms, says an empty list is right, and forbids nothing")
    func promptExplainsFactsAndTerms() {
        let prompt = CodexRunner.prompt(for: request())
        #expect(prompt.contains("facts"))
        #expect(prompt.contains("terms"))
        #expect(prompt.lowercased().contains("empty"))
        #expect(prompt.lowercased().contains("never invent") || prompt.lowercased().contains("do not invent"))
        #expect(!prompt.lowercased().contains("read-only"),
                "Codex takes work briefs too now")
        #expect(prompt.lowercased().contains("do what the brief asks"))
    }

    @Test("the answer file's facts and terms reach the answer, and their absence is not a failure")
    func parsesFactsAndTerms() throws {
        let withBoth = #"{"spoken":"s","detail":"d","facts":[{"file":"LookupRunner.swift","lines":424}],"terms":[{"term":"fork","explanation":"A copy of the parent session's history under a new id."}]}"#
        let rich = try CodexRunner.parse(Data(withBoth.utf8)).get()
        #expect(rich.facts == #"[{"file":"LookupRunner.swift","lines":424}]"#)
        #expect(rich.terms == [LookupTerm(term: "fork",
                                                  explanation: "A copy of the parent session's history under a new id.")])

        let plain = try CodexRunner.parse(Data(answerJSON.utf8)).get()
        #expect(plain.facts == "[]")
        #expect(plain.terms.isEmpty)

        let strictWire = #"{"spoken":"s","detail":"d","facts":"[{\"file\":\"LookupRunner.swift\",\"lines\":424}]","terms":null,"units":null,"debrief":null}"#
        #expect(try CodexRunner.parse(Data(strictWire.utf8)).get().facts
                == #"[{"file":"LookupRunner.swift","lines":424}]"#)
    }

    @Test("Codex carries a recipe through its strict output schema")
    func parsesRecipe() throws {
        let json = #"{"spoken":"Built it.","detail":"The deck is ready.","recipe":{"kind":"open_slide","command":null,"cwd":"slides","port_hint":null,"ready_path":null,"title":"Pitch"}}"#
        #expect(try CodexRunner.parse(Data(json.utf8)).get().recipe
                == ServeRecipe(kind: .openSlide, cwd: "slides", title: "Pitch"))

        let root = try #require(try JSONSerialization.jsonObject(with: Data(CodexRunner.outputSchemaJSON.utf8)) as? [String: Any])
        let properties = try #require(root["properties"] as? [String: Any])
        #expect(properties["recipe"] != nil)
    }

    @Test("the Codex output schema is strict at every object while optional fields remain nullable")
    func outputSchemaIsStrict() throws {
        let root = try #require(
            try JSONSerialization.jsonObject(with: Data(CodexRunner.outputSchemaJSON.utf8))
                as? [String: Any]
        )

        func check(_ value: Any, at path: String) {
            guard let object = value as? [String: Any] else { return }
            if object["type"] as? String == "object" || object["properties"] != nil {
                let properties = object["properties"] as? [String: Any] ?? [:]
                #expect(object["additionalProperties"] as? Bool == false,
                        "\(path) must reject undeclared keys")
                #expect(Set(object["required"] as? [String] ?? []) == Set(properties.keys),
                        "\(path) must require every declared property")
                for (key, child) in properties { check(child, at: "\(path).\(key)") }
            }
            if let items = object["items"] { check(items, at: "\(path)[]") }
            for (index, child) in (object["anyOf"] as? [Any] ?? []).enumerated() {
                check(child, at: "\(path).anyOf[\(index)]")
            }
        }
        check(root, at: "root")

        let properties = try #require(root["properties"] as? [String: Any])
        let facts = try #require(properties["facts"] as? [String: Any])
        let alternatives = try #require(facts["anyOf"] as? [[String: Any]])
        #expect(alternatives.contains { $0["type"] as? String == "string" })
        #expect(alternatives.contains { $0["type"] as? String == "null" })
    }

    /// The debrief travels on the same payload, so it reaches the answer through the `-o` file exactly as it
    /// does through the Claude envelope.
    @Test("a debrief in the answer file reaches the answer, and a plain answer still carries none")
    func parsesADebrief() throws {
        let json = """
            {"spoken":"s","detail":"d","debrief":{"background":"b","goal":"g",\
            "changes":[{"file":"CodexRunner.swift","why":"It writes the schema.","hunk":"@@ -1 +1 @@\\n+x"}],\
            "verified":["read the file"],"notVerified":[]}}
            """
        let debrief = try #require(try CodexRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.changes.map(\.file) == ["CodexRunner.swift"])
        #expect(debrief.verified == ["read the file"])
        #expect(debrief.notVerified.isEmpty)
        #expect(try CodexRunner.parse(Data(answerJSON.utf8)).get().debrief == nil)
    }

    /// A second agent's review reaches the same field.
    @Test("a review's findings reach the answer through Codex's own file")
    func parsesFindings() throws {
        let json = """
            {"spoken":"s","detail":"d","debrief":{"background":"b","goal":"g",\
            "changes":[{"file":"CodexRunner.swift","why":"It writes the schema.","hunk":"@@ -1 +1 @@\\n+x"}],\
            "findings":[{"severity":"medium","file":"CodexRunner.swift","line":12,"finding":"the timeout is not traced"}]}}
            """
        let debrief = try #require(try CodexRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.findings.map(\.severity) == [.medium])
        #expect(debrief.findings.first?.line == 12)
    }

    /// The whole argv, in order — same reasoning as `LookupRunnerTests`' `chosenArgv`: what breaks is not a
    /// missing flag but a plausible command that means something else.
    @Test("the exact argv a chosen Codex look-up produces")
    func chosenArgv() {
        var options = CodexRunner.Options()
        options.model = ModelCatalog.ID.gpt56Terra
        options.effort = "minimal"
        options.sandbox = "read-only"
        let paths = CodexRunner.Paths(schema: "/tmp/schema.json", output: "/tmp/out.json")
        #expect(CodexRunner.arguments(for: request(), paths: paths, options: options) == [
            "--search", "exec", "-c", "approval_policy=\"on-request\"",
            "-c", "approvals_reviewer=\"auto_review\"",
            "-C", FileManager.default.temporaryDirectory.path, "--skip-git-repo-check",
            "--json",
            "--output-schema", "/tmp/schema.json", "-o", "/tmp/out.json",
            "-m", ModelCatalog.ID.gpt56Terra,
            "-c", "model_reasoning_effort=\"none\"",
            "-s", "read-only",
            "-",
        ])
    }

    @Test("the answer is read from the output file, never from stdout")
    func answerFromFile() throws {
        let capture = FileManager.default.temporaryDirectory.appendingPathComponent("codex-stdin-\(UUID()).txt").path
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: answerJSON, captureFile: capture,
                                               streamLines: [runningLine])
        let activity = ActivityBox()
        let answer = try CodexRunner.run(request(), options: options,
                                         onActivity: { activity.accept($0) }).get()
        #expect(answer.spoken == "PELICAN")
        #expect(answer.detail == "Creating probe.txt was denied.")
        #expect(try String(contentsOfFile: capture, encoding: .utf8).contains("what is the codeword?"))
        #expect(activity.lines == ["Running: ls -la"],
                "stdout is the feed; the answer still comes only from the -o file")
    }

    @Test("the final answer retains served recipes and report metadata while attaching the streamed thread", arguments: ["mockup", "dev_server"])
    func answerFromFileKeepsRecipeAndMetadata(kind: String) throws {
        let command = kind == "mockup" ? "null" : #""npm run dev -- --host 127.0.0.1 --port {port}""#
        let cwd = kind == "mockup" ? "design/mockups/first-launch" : "web/saral-landing"
        let output = """
        {"spoken":"Built it.","detail":"Ready to preview.","recipe":{"kind":"\(kind)","command":\(command),"cwd":"\(cwd)","port_hint":5173,"ready_path":"/","title":"Onboarding"},"mode":"explanation","promise":"You can try the flow.","usual_answer":"A static screenshot cannot be clicked.","follow_ups":["What happens after signup?"],"memories":[{"source":"/tmp/onboarding.html","title":"Onboarding","text":"The mockup has three steps.","locator":""}]}
        """
        let parsed = try CodexRunner.parse(Data(output.utf8)).get()
        #expect(parsed.recipe != nil)
        #expect(parsed.mode == .explanation)
        #expect(!parsed.memories.isEmpty)
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: output,
            streamLines: [#"{"type":"thread.started","thread_id":"preview-thread"}"#])
        defer { if let binary = options.binaryOverride { try? FileManager.default.removeItem(atPath: binary) } }
        let answer = try CodexRunner.run(request(), options: options).get()
        #expect(answer.sessionID == "preview-thread")
        #expect(answer.recipe == parsed.recipe)
        #expect(answer.mode == parsed.mode)
        #expect(answer.promise == parsed.promise)
        #expect(answer.usualAnswer == parsed.usualAnswer)
        #expect(answer.followUps == parsed.followUps)
        #expect(answer.memories == parsed.memories)
    }

    @Test("the Codex runner keeps the reporting model's typed media intent")
    func answerFromFileKeepsMediaIntent() throws {
        let output = #"{"spoken":"s","detail":"d","units":[{"kind":"claim","title":"Journey","evidence":["Queue.swift:40"]}],"media":{"kind":"video","reason":"A visual sequence helps.","title":"Journey","summary":"One request moves.","narration":"First it queues.","target_unit_titles":["Journey"]}}"#
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: output, streamLines: [runningLine])
        let answer = try CodexRunner.run(request(), options: options).get()
        #expect(answer.media == .init(kind: .video, reason: "A visual sequence helps.",
                                      title: "Journey", summary: "One request moves.",
                                      narration: "First it queues.", targetUnitTitles: ["Journey"]))
    }

    @Test("Codex command events reach the working-island stream and increment its tool count")
    func codexCommandsReachWorkingIsland() throws {
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: answerJSON, streamLines: [runningLine])
        let raw = RawEventBox()

        _ = try CodexHarness(base: options).run(request(), settings: HarnessRunSettings(), cancellation: nil,
                                                permissionHandler: nil, onActivity: nil,
                                                onRawEvent: { raw.accept($0) }).get()

        var document = WorkingDocumentBuilder(title: "How copy-paste works")
        for event in raw.events { document.ingest(event) }
        #expect(document.stepCount == 1,
                "the Codex command was visible in the activity feed but missing from the island counters")
    }

    @Test("an empty output file is a stated failure, not an empty answer")
    func emptyOutput() throws {
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: "")
        guard case .failure(.envelopeUnparseable) = CodexRunner.run(request(), options: options) else {
            Issue.record("expected envelopeUnparseable"); return
        }
    }

    @Test("a non-zero exit is a stated failure carrying stderr")
    func nonZeroExit() throws {
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: answerJSON, status: 2)
        guard case let .failure(.commandFailed(status, _)) = CodexRunner.run(request(), options: options) else {
            Issue.record("expected commandFailed"); return
        }
        #expect(status == 2)
    }

    @Test("a JSON stdout failure is preserved when Codex leaves stderr empty")
    func stdoutFailureDiagnostic() throws {
        let apiBody = #"{"type":"error","error":{"code":"invalid_json_schema","message":"Canvas schema was rejected."}}"#
        let event: [String: Any] = [
            "type": "turn.failed",
            "error": ["message": apiBody]
        ]
        let stdout = try JSONSerialization.data(withJSONObject: event)
        let diagnostic = CodexRunner.failureDiagnostic(stderr: Data(), stdout: stdout)

        #expect(diagnostic == "Canvas schema was rejected.")
    }

    @Test("an expired MCP credential becomes a short reconnect instruction, not a transport diagnostic")
    func expiredMCPAuthenticationHasAnActionableReason() {
        let diagnostic = #"2026-09-16T18:22:20Z ERROR rmcp::transport::worker: worker quit with fatal: Transport channel closed, when AuthRequired(AuthRequiredError { www_authenticate_header: "Bearer error=\"invalid_token\"", resource_metadata="https://gbrain-marmik.fly.dev/.well-known/oauth-protected-resource" })"#
        let failure = CodexRunner.commandFailure(status: 1, stderr: Data(diagnostic.utf8), stdout: Data())

        #expect(failure.spokenReason == "the agent could not start because the gbrain MCP connection's sign-in expired; reconnect it in Codex and try again")
        #expect(!failure.spokenReason.contains("Transport channel closed"))
        #expect(!failure.spokenReason.contains("invalid_token"))
        guard case let .commandFailedExplained(status, stderr, _) = failure else {
            Issue.record("expected commandFailedExplained, got \(failure)"); return
        }
        #expect(status == 1)
        #expect(stderr == diagnostic, "the complete diagnostic stays on the failure for the trace")
        #expect(!LookupFailure.commandFailed(status: 1, stderr: diagnostic).spokenReason.contains("Codex"))
    }

    @Test("a cancelled run reports cancelled, promptly", .timeLimit(.minutes(1)))
    func cancels() throws {
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: answerJSON, sleepSeconds: 20)
        options.idleTimeout = 30
        let token = ProcessRunner.CancelToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { token.cancel() }
        let started = Date()
        guard case .failure(.cancelled) = CodexRunner.run(request(), options: options, cancellation: token) else {
            Issue.record("expected cancelled"); return
        }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    // MARK: - The same idle rule, on the other agent

    /// `codex exec --json` narrates one JSON object per line exactly as `claude` does, so the rule is the
    /// same one: any line is progress, and only silence ends a run.
    @Test("a codex run that keeps narrating outlives an idle window shorter than it",
          .timeLimit(.minutes(1)))
    func chattyCodexOutlivesTheIdleWindow() throws {
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: answerJSON,
                                               streamLines: Array(repeating: runningLine, count: 8),
                                               paceSeconds: 0.5)
        options.idleTimeout = 1.5
        options.readerGrace = 1

        let answer = try CodexRunner.run(request(), options: options).get()
        #expect(answer.spoken == "PELICAN", "a codex run that never went quiet was ended anyway")
    }

    @Test("a codex run that goes quiet ends on silence, and says so", .timeLimit(.minutes(1)))
    func silentCodexEndsOnSilence() throws {
        var options = CodexRunner.Options()
        options.binaryOverride = try fakeCodex(lastMessage: answerJSON, sleepSeconds: 20)
        options.idleTimeout = 1.5
        options.readerGrace = 1

        guard case let .failure(failure) = CodexRunner.run(request(), options: options) else {
            Issue.record("expected a failure against a fixture that says nothing for 20s"); return
        }
        #expect(failure.spokenReason.contains("went quiet for"),
                "the reason must name idleness: \(failure.spokenReason)")
    }

    @Test("a codex look-up keeps a five-minute idle window, where claude's lane keeps two")
    func codexIdleWindowDefault() {
        #expect(CodexRunner.Options().idleTimeout == 300,
                "codex does not narrate a long search-and-reason step; 120 s ended real work mid-run on 2026-09-21")
    }

    // MARK: - The registry picks the runner

    @Test("the registry sends an agent:codex brief to Codex and a Claude one to Claude, and forwards the feed from both")
    func lanePicksRunner() throws {
        var codexOptions = CodexRunner.Options()
        codexOptions.binaryOverride = try fakeCodex(lastMessage: answerJSON, streamLines: [runningLine])
        let claudeScript = FileManager.default.temporaryDirectory.appendingPathComponent("fake-claude-\(UUID()).sh").path
        let claudeStream = "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Read\",\"input\":{\"file_path\":\"/repo/README.md\"}}]}}"
        // Two `read`s, never `cat`: the Claude lane now holds stdin OPEN for the length of the run so a
        // permission answer has somewhere to arrive, and it opens with a handshake line and the prompt. A
        // fixture that drained to end-of-file would deadlock — the child waiting for an EOF that only its own
        // result line produces.
        try "#!/bin/sh\nIFS= read -r handshake\nIFS= read -r prompt\nprintf '%s\\n' '\(claudeStream)'\nprintf '%s' '{\"type\":\"result\",\"structured_output\":{\"spoken\":\"from claude\",\"detail\":\"d\"}}'\n"
            .write(toFile: claudeScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claudeScript)
        let registry = HarnessRegistry(
            [ClaudeHarness(base: LookupRunner.Options(commandOverride: (claudeScript, []))),
             CodexHarness(base: codexOptions)],
            default: .claude)
        func run(_ request: LookupRequest, onActivity: @escaping @Sendable (String) -> Void)
            -> Result<LookupAnswer, LookupFailure> {
            registry.adapter(for: request.verb)!.run(request, settings: HarnessRunSettings(), cancellation: nil,
                                                     permissionHandler: nil, onActivity: onActivity,
                                                     onRawEvent: nil)
        }

        let codexActivity = ActivityBox()
        let viaCodex = try run(request(), onActivity: { codexActivity.accept($0) }).get()
        #expect(viaCodex.spoken == "PELICAN")
        #expect(codexActivity.lines == ["Running: ls -la"])

        let claudeActivity = ActivityBox()
        let claudeBrief = LookupRequest(runID: runID, brief: "q", cwd: FileManager.default.temporaryDirectory.path,
                                               parentSessionID: nil, verb: .claude)
        let viaClaude = try run(claudeBrief, onActivity: { claudeActivity.accept($0) }).get()
        #expect(viaClaude.spoken == "from claude")
        #expect(claudeActivity.lines == ["Reading README.md"])
    }
}

}
