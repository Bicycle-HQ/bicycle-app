import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Decide
@testable import Compose
@testable import Work
@testable import TestSupport

// The one-off headless fork.

/// A `claude` stand-in.
private func promptContent(inCapturedLine line: String) -> String? {
    guard let data = line.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let message = object["message"] as? [String: Any] else { return nil }
    return message["content"] as? String
}

private func fakeClaude(lines: [String], status: Int32 = 0, captureFile: String? = nil,
                        sleepSeconds: Int = 0, paceSeconds: Double = 0) throws -> (binary: String, args: [String]) {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-lookup-\(UUID()).sh").path
    let capture = captureFile ?? "/dev/null"
    let sleep = sleepSeconds > 0 ? "sleep \(sleepSeconds)\n" : ""
    let pace = paceSeconds > 0 ? "sleep \(paceSeconds)\n" : ""
    let emit = lines.map { "printf '%s\\n' '\($0)'\n" + pace }.joined()
    let script = """
        #!/bin/sh
        IFS= read -r handshake
        IFS= read -r prompt
        printf '%s\\n' "$handshake" > '\(capture)'
        printf '%s\\n' "$prompt" >> '\(capture)'
        \(sleep)\(emit)exit \(status)
        """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return (path, [])
}

/// `while IFS= read -r _; do :; done` is the whole fixture: it returns only on EOF. Against a runner that
/// closes stdin on `.result` and nothing else, that is a deadlock — the result waits on the close and the
/// close waits on the result — and the run sits there until its own timeout.
private func fakeWithholdingClaude(before: [String], result: String,
                                   exitsAfterResult: Bool = true) throws -> (binary: String, args: [String]) {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-withhold-\(UUID()).sh").path
    let emit = before.map { "printf '%s\\n' '\($0)'\n" }.joined()
    let ending = exitsAfterResult ? "exit 0" : "sleep 60"
    let script = """
        #!/bin/sh
        IFS= read -r handshake
        IFS= read -r prompt
        \(emit)while IFS= read -r _; do :; done
        printf '%s\\n' '\(result)'
        \(ending)
        """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return (path, [])
}

/// A `claude` stand-in that takes a second user message mid-run.
private func fakeTwoTurnClaude(captureFile: String, firstTurn: [String],
                               secondTurn: [String], secondTurnDelay: Int = 0,
                               withheldLast: String? = nil) throws -> (binary: String, args: [String]) {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-two-turn-\(UUID()).sh").path
    let emitFirst = firstTurn.map { "printf '%s\\n' '\($0)'\n" }.joined()
    let emitSecond = secondTurn.map { "printf '%s\\n' '\($0)'\n" }.joined()
    let script = """
        #!/bin/sh
        IFS= read -r handshake
        IFS= read -r prompt
        printf '%s\\n' '\(readingLine)'
        IFS= read -r message
        printf '%s\\n' "$message" > '\(captureFile)'
        \(emitFirst)\(secondTurnDelay > 0 ? "sleep \(secondTurnDelay)\n" : "")\(emitSecond)while IFS= read -r _; do :; done
        \(withheldLast.map { "printf '%s\\n' '\($0)'\n" } ?? "")exit 0
        """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return (path, [])
}

private let envelope = #"{"type":"result","subtype":"success","session_id":"abc","total_cost_usd":0.08,"is_error":false,"structured_output":{"spoken":"Four callers, all in CanvasCore.","detail":"ProcessRunner is called from DigestExtractor, ConversationSummarizer, FactStoreInitializer and SessionDiscovery."}}"#

/// The end of a `--json-schema` turn, in the shape the real stream carries it (see
/// `Tests/Fixtures/agent-stream/structured-output-end-of-turn.jsonl`): the agent calls `StructuredOutput`,
/// the CLI answers it, and the turn is over.
private let structuredOutputCall = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_016ot","name":"StructuredOutput","input":{"spoken":"Four callers, all in CanvasCore.","detail":"ProcessRunner is called from four places."}}]}}"#
private let structuredOutputResult = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_016ot","type":"tool_result","content":"Structured output provided successfully"}]}}"#

/// One `tool_use` line, in the captured stream shape — what the run emits before it answers, and what the
/// pane shows while it is still away.
private let readingLine = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/repo/README.md"}}]}}"#

/// One assistant TEXT block — what the agent had already said by the time a hung tool call took the rest of
/// the run down with it. No apostrophes: the fixture emits this from a single-quoted `printf`.
private let assistantTextLine = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"The order book grew 24 percent year on year."}]}}"#

/// True exactly once, from whichever reader thread asks first.
private final class DeliveredOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

/// Collects the activity callback from the reader thread.
private final class ActivityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    func accept(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
}

/// Collects the raw-event callback from the reader thread.
private final class RawEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [AgentStreamEvent] = []
    func accept(_ event: AgentStreamEvent) { lock.lock(); _events.append(event); lock.unlock() }
    var events: [AgentStreamEvent] { lock.lock(); defer { lock.unlock() }; return _events }
}

extension ProcessGlobalStateTests {

@Suite(.serialized)
struct LookupRunnerTests {

    private let runID = UUID()

    private func request(parent: String? = "main-session", verb: LookupVerb = .claude) -> LookupRequest {
        LookupRequest(runID: runID, brief: "which files call ProcessRunner?",
                             cwd: FileManager.default.temporaryDirectory.path,
                             parentSessionID: parent, verb: verb)
    }

    // MARK: - The background agent is not restricted

    /// "We just want a background agent and a foreground agent. Let the user manage tools from the agent they
    /// use." So no permission mode and no tool allow/deny list is sent for ANY verb: the user's own `claude`
    /// settings govern what the background agent may do, exactly as they do in a terminal.
    @Test("the background agent sends no tool restriction — the user's claude settings govern")
    func noToolRestriction() {
        let args = LookupRunner.arguments(for: request(verb: .claude), options: LookupRunner.Options())
        #expect(!args.contains("--disallowedTools") && !args.contains("--tools") && !args.contains("--allowedTools"),
                "tool restriction is the user's setting, not Canvas's")
    }

    // MARK: - Background permission mode

    /// The new default asks less by asking AT ALL — `--permission-mode auto` runs shell commands and edits
    /// without prompting and still escalates through `--permission-prompt-tool stdio`
    /// (`AgentConversation.flags`) for anything beyond that.
    @Test("the default options send auto permission mode for the background agent")
    func backgroundPermissionModeDefaultsToAuto() {
        let args = LookupRunner.arguments(for: request(), options: LookupRunner.Options())
        #expect(args.contains("--permission-mode") && args.contains("auto"))
    }

    @Test("permissionMode nil omits the flag — the .inherit setting, today's old behaviour")
    func permissionModeNilOmitsFlag() {
        var options = LookupRunner.Options()
        options.permissionMode = nil
        let args = LookupRunner.arguments(for: request(), options: options)
        #expect(!args.contains("--permission-mode"))
    }

    // MARK: - Reasoning effort

    /// `--effort` has no `auto`.
    @Test("no effort chosen sends no --effort flag at all")
    func effortNilOmitsFlag() {
        let args = LookupRunner.arguments(for: request(), options: LookupRunner.Options())
        #expect(!args.contains("--effort"), "the model default is the absent flag, not a value")
    }

    /// Right after `--model`, because the two are read together by anyone reading a trace or a `ps` line: the
    /// pair says what was asked of whom.
    @Test("a chosen effort ships as --effort, immediately after --model")
    func effortFlagFollowsModel() {
        var options = LookupRunner.Options()
        // Both, because the ordering rule is about the PAIR — and since the model moved to Settings, options
        // with no model of their own would have no `--model` for `--effort` to follow.
        options.model = "claude-sonnet-5"
        options.effort = "high"
        let args = LookupRunner.arguments(for: request(), options: options)
        guard let model = args.firstIndex(of: "--model"), let effort = args.firstIndex(of: "--effort") else {
            Issue.record("expected both --model and --effort in \(args)"); return
        }
        #expect(effort == model + 2, "--effort belongs directly after --model <id>")
        #expect(args[effort + 1] == "high")
    }

    /// The whole argv, in order, for a look-up dispatched from the dialog with something other than the
    /// defaults chosen.
    @Test("the exact argv a chosen look-up produces")
    func chosenArgv() {
        var options = LookupRunner.Options()
        options.model = "claude-fable-5-1"
        options.effort = "xhigh"
        options.permissionMode = "plan"
        options.noServeHookPath = "/Users/x/.canvas-mac/no-serve-hook.sh"
        #expect(LookupRunner.arguments(for: request(), options: options) == [
            "-p",
            "--resume", "main-session", "--fork-session",
            "--session-id", runID.uuidString.lowercased(),
            "--permission-mode", "plan",
            "--settings", NoServeHook.claudeSettingsJSON(scriptPath: "/Users/x/.canvas-mac/no-serve-hook.sh"),
            "--output-format", "stream-json", "--verbose",
            "--input-format", "stream-json", "--permission-prompt-tool", "stdio",
            "--json-schema", LookupRunner.schemaJSON,
            "--model", "claude-fable-5-1",
            "--effort", "xhigh",
        ])
    }

    @Test("a cwd that does not exist is a stated launch failure, not a crash")
    func missingCwd() throws {
        let options = LookupRunner.Options(commandOverride: try fakeClaude(lines: [envelope]))
        let bad = LookupRequest(runID: runID, brief: "q", cwd: "/nonexistent/\(UUID())", parentSessionID: nil)
        guard case .failure(.launchFailed) = LookupRunner.run(bad, options: options) else {
            Issue.record("expected launchFailed"); return
        }
    }

    // MARK: - The command

    @Test("a lookup with a parent forks it and pins its own id")
    func forkArguments() {
        let args = LookupRunner.arguments(for: request(), options: LookupRunner.Options())
        #expect(args.first == "-p")
        #expect(args.contains("--resume") && args.contains("main-session"))
        #expect(args.contains("--fork-session"), "bare --resume is two writers on one transcript (VOI-70)")
        #expect(args.contains("--session-id") && args.contains(runID.uuidString.lowercased()))
        #expect(args.contains("--output-format") && args.contains("stream-json"),
                "the run narrates itself line by line so the pane can show what it is doing")
        #expect(args.contains("--verbose"), "stream-json emits nothing without it")
        #expect(args.contains("--json-schema"))
        #expect(!args.contains("--max-budget-usd"), "no budget cap by default — the owner's call")
        #expect(!args.contains("--model"),
                "the model comes from Settings via applyDispatchDefaults, not from a literal here")
    }

    /// Two answers to one question is how a pin silently stops meaning anything.
    @Test("the options carry no model of their own — Settings is the one source")
    func modelDefaultsToSettings() {
        #expect(LookupRunner.Options().model == nil)
        #expect(VoiceTuningSettings.defaultLookupModel == ModelCatalog.Role.dispatchClaude)
    }

    @Test("a lookup with no parent starts cold — no resume, no fork")
    func coldArguments() {
        let args = LookupRunner.arguments(for: request(parent: nil), options: LookupRunner.Options())
        #expect(!args.contains("--resume"))
        #expect(!args.contains("--fork-session"))
        #expect(args.contains("--session-id"))
    }

    // MARK: - Resuming the board's own session

    @Test("a resident request resumes the board session and mints no session id of its own")
    func residentFlags() {
        let request = LookupRequest(runID: UUID(), brief: "q", cwd: "/tmp",
                                           parentSessionID: "ignored", resumeID: "sess-1", verb: .claude)
        let args = LookupRunner.arguments(for: request, options: .init())
        #expect(args.contains("--resume"))
        #expect(args[args.firstIndex(of: "--resume")! + 1] == "sess-1")
        #expect(!args.contains("--fork-session"))
        #expect(!args.contains("--session-id"))
        #expect(request.sessionID == "sess-1")
    }

    @Test("a cold request still runs under its own run id")
    func coldSessionID() {
        let id = UUID()
        let request = LookupRequest(runID: id, brief: "q", cwd: "/tmp", parentSessionID: nil, verb: .claude)
        #expect(request.sessionID == id.uuidString.lowercased())
    }

    /// The whole-argv pin for the third case, for `chosenArgv`'s reason: a resident run differs from a fork
    /// by which flags are ABSENT, and absence is what a flag-by-flag check is worst at proving.
    @Test("the exact argv a resident look-up produces")
    func residentArgv() {
        var options = LookupRunner.Options()
        options.model = "claude-fable-5-1"
        options.effort = "xhigh"
        options.permissionMode = "plan"
        let request = LookupRequest(runID: runID, brief: "q", cwd: "/tmp",
                                           parentSessionID: nil, resumeID: "sess-1", verb: .claude)
        #expect(LookupRunner.arguments(for: request, options: options) == [
            "-p",
            "--resume", "sess-1",
            "--permission-mode", "plan",
            "--output-format", "stream-json", "--verbose",
            "--input-format", "stream-json", "--permission-prompt-tool", "stdio",
            "--json-schema", LookupRunner.schemaJSON,
            "--model", "claude-fable-5-1",
            "--effort", "xhigh",
        ])
    }

    @Test("a forked request runs under its own minted id, not its parent's")
    func forkSessionID() {
        #expect(request().sessionID == runID.uuidString.lowercased())
    }

    @Test("there is no budget flag to configure; an explicit model overrides the pin")
    func optionalFlags() {
        var options = LookupRunner.Options()
        options.model = "claude-haiku-4-5"
        let args = LookupRunner.arguments(for: request(), options: options)
        #expect(!args.contains("--max-budget-usd"),
                "VOI-167: the lane runs under the owner's own Claude login, bounded by the timeout")
        #expect(args.contains("--model") && args.contains("claude-haiku-4-5"))
    }

    /// What replaces it is not a permission to write; it is the absence of a prohibition.
    @Test("the prompt carries the brief, says the answer is for the ear, and forbids nothing")
    func promptShape() {
        let prompt = LookupRunner.prompt(for: request())
        #expect(prompt.contains("which files call ProcessRunner?"))
        #expect(prompt.lowercased().contains("spoken"))
        #expect(!prompt.lowercased().contains("read-only"),
                "every brief comes here now, work included")
        #expect(!prompt.lowercased().contains("do not change anything"))
        #expect(prompt.lowercased().contains("do what the brief asks"),
                "the brief says what this run is; nothing else decides")
    }

    /// Telling the researcher what was asked for only pays off if the rules describe supported forms without
    /// manufacturing a what-if model when no grounded relationship exists.
    @Test("the researcher's rules describe forms and require a grounded what-if model")
    func rulesTieFormToUnit() {
        let prompt = LookupRunner.prompt(for: request())
        #expect(prompt.contains("When they asked for a walk, send a `loop` unit"))
        #expect(prompt.contains("For a what-if, send a `world` only when a valid grounded relationship is available"))
        #expect(prompt.contains("When they asked for a comparison, send a unit with `variant` lines"))
    }

    /// A question about how a dependency works was answered from this repository's calls into it, when the
    /// source is checked out locally.
    @Test("the researcher's rules say to read a dependency's checkout when the subject lives there")
    func rulesSayReadTheCheckout() {
        let prompt = LookupRunner.prompt(for: request())
        #expect(prompt.contains(".build/checkouts"))
    }

    // MARK: - The agent is told what it is

    /// It is not one: a board keeps one lookup session and every question after the first resumes it, so an
    /// agent told it is a one-off would re-read what it had already read.
    @Test("the prompt opens with the role statement and no longer calls the agent a one-off")
    func promptOpensWithTheRoleStatement() {
        let prompt = LookupRunner.prompt(for: request())
        #expect(prompt.hasPrefix(LookupRunner.roleStatement))
        #expect(!prompt.contains("one-off"))
        #expect(LookupRunner.roleStatement.contains("You keep this session across questions"))
    }

    /// Codex takes the same statement with one sentence changed when it starts a new thread, so a fresh run
    /// is not told it remembers. A resumed thread takes the resident statement.
    @Test("the codex prompt opens with the same role statement, saying it starts cold")
    func codexPromptOpensWithTheColdRoleStatement() {
        let prompt = CodexRunner.prompt(for: request(verb: .codex))
        #expect(prompt.hasPrefix(CodexRunner.coldRoleStatement))
        #expect(prompt.contains("You start cold each time."))
        #expect(!prompt.contains("You keep this session across questions"))
        #expect(!prompt.contains("one-off"))
    }

    /// A spoken answer cannot wait on any of that, so the statement said so — in both lanes, since the cold
    /// statement is derived from this one.
    @Test("the role statement tells the researcher to answer from evidence it inspects in this turn")
    func roleStatementAnswersWithinTheTurn() {
        for statement in [LookupRunner.roleStatement, CodexRunner.coldRoleStatement] {
            #expect(statement.contains("Answer from evidence you inspect in this turn"))
        }
        #expect(LookupRunner.prompt(for: request()).contains("Answer from evidence you inspect in this turn"))
        #expect(CodexRunner.prompt(for: request(verb: .codex))
            .contains("Answer from evidence you inspect in this turn"))
    }

    @Test("the role statement tells the agent to do the work itself, not hand it on")
    func roleStatementForbidsHandingTheWorkOn() {
        let sentence = "You are the agent Bicycle dispatched: do the work yourself in this run and report the result; do not hand it to another agent or sub-agent."
        for statement in [LookupRunner.roleStatement, CodexRunner.coldRoleStatement] {
            #expect(statement.contains(sentence))
        }
        #expect(LookupRunner.prompt(for: request()).contains(sentence))
        #expect(CodexRunner.prompt(for: request(verb: .codex)).contains(sentence))
    }

    @Test("the researcher may use available tools and must research external facts beyond the repository")
    func roleStatementAllowsAvailableTools() {
        for statement in [LookupRunner.roleStatement, CodexRunner.coldRoleStatement] {
            #expect(statement.contains("Use any relevant capability this harness makes available"))
            #expect(statement.contains("web or browsing tools"))
            #expect(statement.contains("just because it is absent from the starting directory"))
            #expect(statement.contains("starting context, not a boundary"))
            #expect(statement.contains("search across multiple credible sources"))
            #expect(statement.contains("connected MCP servers"))
        }
    }

    /// `FollowUpDriver` routes on `debrief`'s presence, and the agent is the only party that can fill it — so
    /// the rule it is given has to cover a change the agent MADE, not only one somebody else made and it was
    /// asked about.
    @Test("the debrief rule covers a change the agent made, not only one it was asked about")
    func debriefRuleCoversWorkTheAgentDid() {
        let rules = LookupRunner.structuredFieldsRules.lowercased()
        #expect(rules.contains("carrying out this brief"),
                "a brief you carried out is a change, and the one you know best")
        #expect(rules.contains("edited") || rules.contains("changed anything")
                || rules.contains("made a change"),
                "and say plainly when that is: you changed something")
    }

    // MARK: - The envelope

    @Test("the answer is the `result` line of the stream, not the last thing printed")
    func parsesResultLineFromStream() throws {
        let stream = [
            #"{"type":"system","subtype":"init","session_id":"abc"}"#,
            "Client.listTools() called but server does not advertise tools capability",
            readingLine,
            envelope,
            "SessionEnd hook failed: Hook cancelled",
        ].joined(separator: "\n") + "\n"
        let answer = try LookupRunner.parse(Data(stream.utf8)).get()
        #expect(answer.spoken == "Four callers, all in CanvasCore.")
        #expect(answer.costUSD == 0.08)
    }

    @Test("a stream that never reaches a result line is unparseable, not a guess")
    func streamWithoutResultLine() {
        let stream = ["{\"type\":\"system\",\"subtype\":\"init\"}", readingLine].joined(separator: "\n")
        guard case .failure(.envelopeUnparseable) = LookupRunner.parse(Data(stream.utf8)) else {
            Issue.record("expected envelopeUnparseable"); return
        }
    }

    @Test("structured_output is the answer")
    func parsesStructuredOutput() throws {
        let answer = try LookupRunner.parse(Data(envelope.utf8)).get()
        #expect(answer.spoken == "Four callers, all in CanvasCore.")
        #expect(answer.detail.hasPrefix("ProcessRunner is called from"))
        #expect(answer.sessionID == "abc")
        #expect(answer.costUSD == 0.08)
    }

    @Test("a JSON string in `result` is accepted when structured_output is absent")
    func parsesResultString() throws {
        let json = #"{"result":"{\"spoken\":\"s\",\"detail\":\"d\"}"}"#
        let answer = try LookupRunner.parse(Data(json.utf8)).get()
        #expect(answer.spoken == "s" && answer.detail == "d")
    }

    @Test("is_error surfaces the agent's own message, never a parsed non-answer")
    func agentError() {
        let json = #"{"is_error":true,"result":"Not logged in"}"#
        guard case let .failure(.agentError(message)) = LookupRunner.parse(Data(json.utf8)) else {
            Issue.record("expected agentError"); return
        }
        #expect(message == "Not logged in")
    }

    @Test("the tail of stdout is not an answer")
    func garbageIsUnparseable() {
        let stdout = "alpha\nSessionEnd hook failed: Hook cancelled\n"
        guard case .failure(.envelopeUnparseable) = LookupRunner.parse(Data(stdout.utf8)) else {
            Issue.record("expected envelopeUnparseable"); return
        }
    }

    // MARK: - Facts and terms

    /// The structured data behind the answer, and the words a reader would have asked about.
    @Test("facts and terms come back off the payload, the array re-serialised compactly")
    func parsesFactsAndTerms() throws {
        let json = """
        {"type":"result","structured_output":{"spoken":"Three tickets.","detail":"VOI-80, VOI-82, VOI-91.",        "facts":[{"id":"VOI-80","state":"Todo","estimate":3},{"id":"VOI-82","state":"Done","estimate":1}],        "terms":[{"term":"adjunct question","explanation":"A question the reader would have asked about a word in the answer."}]}}
        """
        let answer = try LookupRunner.parse(Data(json.utf8)).get()
        #expect(answer.facts == #"[{"estimate":3,"id":"VOI-80","state":"Todo"},{"estimate":1,"id":"VOI-82","state":"Done"}]"#)
        #expect(answer.terms == [LookupTerm(term: "adjunct question",
                                                   explanation: "A question the reader would have asked about a word in the answer.")])
    }

    @Test("a payload without facts or terms is still complete — an empty array and no terms")
    func parsesPayloadWithoutFactsOrTerms() throws {
        let answer = try LookupRunner.parse(Data(envelope.utf8)).get()
        #expect(answer.facts == "[]")
        #expect(answer.terms.isEmpty)
    }

    @Test("a recipe is parsed; a legacy preview is kept only so Canvas can refuse it")
    func parsesRecipe() throws {
        let json = #"{"structured_output":{"spoken":"Built it.","detail":"d","recipe":{"kind":"dev_server","command":"pnpm dev","cwd":"apps/web","port_hint":3000,"title":"Landing"}}}"#
        let answer = try LookupRunner.parse(Data(json.utf8)).get()
        #expect(answer.recipe == ServeRecipe(kind: .devServer, command: "pnpm dev", cwd: "apps/web", portHint: 3000, title: "Landing"))
        #expect(answer.preview == nil)

        let legacy = #"{"structured_output":{"spoken":"s","detail":"d","preview":{"url":"http://127.0.0.1:4173","title":"Old"}}}"#
        #expect(try LookupRunner.parse(Data(legacy.utf8)).get().preview != nil)

        let malformed = #"{"structured_output":{"spoken":"s","detail":"kept","recipe":{"kind":"rocket","title":"x"}}}"#
        let kept = try LookupRunner.parse(Data(malformed.utf8)).get()
        #expect(kept.recipe == nil && kept.detail == "kept")
    }

    @Test("the schema offers recipe, not preview, and the prompt forbids starting servers")
    func schemaOffersRecipe() throws {
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any])
        let properties = try #require(parsed["properties"] as? [String: Any])
        #expect(properties["recipe"] != nil)
        #expect(properties["preview"] == nil)
        #expect(LookupRunner.structuredFieldsRules.contains("Never start a server"))
        #expect(LookupRunner.structuredFieldsRules.contains("run_in_background"))
    }

    @Test("the prompt tells the agent where mockups go")
    func promptNamesMockupFolder() {
        #expect(LookupRunner.structuredFieldsRules.contains("design/mockups/"))
    }

    @Test("a malformed term is dropped rather than half-decoded")
    func dropsMalformedTerms() throws {
        let json = #"{"structured_output":{"spoken":"s","detail":"d","terms":[{"term":"stock"},{"term":"flow","explanation":"What moves in and out of a stock."}]}}"#
        let answer = try LookupRunner.parse(Data(json.utf8)).get()
        #expect(answer.terms == [LookupTerm(term: "flow", explanation: "What moves in and out of a stock.")])
    }

    @Test("the schema declares facts and terms without making either required")
    func schemaDeclaresFactsAndTerms() throws {
        let schema = LookupRunner.schemaJSON
        #expect(schema.contains("\"facts\""))
        #expect(schema.contains("\"terms\""))
        #expect(schema.contains("\"recipe\""))
        #expect(schema.contains(#""required":["spoken","detail"]"#),
                "an answer with neither is still a complete answer")
        // The TOP level still has no `additionalProperties` — one there would newly reject payloads both CLIs
        // accept, including every fork that predates a field.
        let parsed = try JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any]
        #expect(parsed?["additionalProperties"] == nil,
                "no additionalProperties at the top level, where one would reject old payloads")
    }

    // MARK: -: the debrief, for a look-up whose subject is a change

    /// A full debrief and the answer it becomes.
    private static let debriefPayload = """
        {"type":"result","structured_output":{"spoken":"It moved the helper.","detail":"d",\
        "debrief":{\
        "background":"The helper was inline in the caller.",\
        "goal":"Give the helper a home of its own.",\
        "changes":[\
        {"file":"b_define_the_helper.swift","why":"The helper has to exist before anyone uses it.","hunk":"@@ -1,2 +1,5 @@\\n+func helper() {}"},\
        {"file":"a_use_the_helper.swift","why":"The caller now calls it.","hunk":"@@ -3,4 +3,4 @@\\n-inline()\\n+helper()"}],\
        "figure":{"kind":"sequence","participants":["Caller","Helper"],\
        "messages":[{"from":"Caller","to":"Helper","label":"the call","duration":"2 ms"}]},\
        "verified":["ran HelperTests, 4 passed"],\
        "notVerified":["the release build"]}}}
        """

    @Test("a full debrief decodes: prose, changes in the order given, the figure, and both evidence lists")
    func parsesAFullDebrief() throws {
        let answer = try LookupRunner.parse(Data(Self.debriefPayload.utf8)).get()
        let debrief = try #require(answer.debrief)
        #expect(debrief.background == "The helper was inline in the caller.")
        #expect(debrief.goal == "Give the helper a home of its own.")
        #expect(debrief.changes.map(\.file) == ["b_define_the_helper.swift", "a_use_the_helper.swift"],
                "causal order, never re-sorted by path")
        #expect(debrief.changes.first?.why == "The helper has to exist before anyone uses it.")
        #expect(debrief.changes.first?.hunk.hasPrefix("@@ ") == true, "a real unified-diff hunk, @@ line first")
        #expect(debrief.figure == .sequence(
            participants: ["Caller", "Helper"],
            messages: [.init(from: "Caller", to: "Helper", label: "the call", duration: "2 ms")]
        ))
        #expect(debrief.verified == ["ran HelperTests, 4 passed"])
        #expect(debrief.notVerified == ["the release build"])
    }

    @Test("a flow figure decodes as nodes and edges")
    func parsesAFlowFigure() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","debrief":{"background":"b","goal":"g",\
            "changes":[{"file":"f.swift","why":"w","hunk":"@@ -1 +1 @@"}],\
            "figure":{"kind":"flow","nodes":[{"id":"mic","label":"Microphone","detail":"the buffer"},{"id":"asr","label":"Transcriber"}],\
            "edges":[{"from":"mic","to":"asr","carries":"buffered audio"}]}}}}
            """
        let debrief = try #require(try LookupRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.figure == .flow(
            nodes: [.init(id: "mic", label: "Microphone", detail: "the buffer"),
                    .init(id: "asr", label: "Transcriber", detail: nil)],
            edges: [.init(from: "mic", to: "asr", carries: "buffered audio")]
        ))
    }

    /// The two that make a debrief a debrief.
    @Test("a debrief with no changes is a read-only run's debrief, not a failure")
    func debriefWithoutChangesIsReadOnly() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d",\
            "debrief":{"background":"b","goal":"g"}}}
            """
        let debrief = try #require(try LookupRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.changes.isEmpty)
        #expect(debrief.background == "b")
    }

    @Test("a debrief missing background and goal names both keys")
    func debriefWithoutProseIsIncomplete() {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d",\
            "debrief":{"changes":[{"file":"f.swift","why":"w","hunk":"@@ -1 +1 @@"}]}}}
            """
        guard case let .failure(.payloadIncomplete(missing)) = LookupRunner.parse(Data(json.utf8)) else {
            Issue.record("expected payloadIncomplete"); return
        }
        #expect(missing == ["background", "goal"])
    }

    /// A figure is the one part of a debrief that can be wrong on its own without costing the document: the
    /// prose and the diff are still the answer.
    @Test("a malformed figure drops the figure and keeps the rest of the debrief")
    func malformedFigureIsDropped() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","debrief":{"background":"b","goal":"g",\
            "changes":[{"file":"f.swift","why":"w","hunk":"@@ -1 +1 @@"}],\
            "figure":{"kind":"venn","circles":2}}}}
            """
        let debrief = try #require(try LookupRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.figure == nil)
        #expect(debrief.background == "b")
        #expect(debrief.changes.count == 1)
    }

    /// Never half-decoded: a `debrief` that is not an object at all is dropped whole, and the answer it came
    /// with still stands.
    @Test("a debrief that is not an object is dropped, and the answer survives")
    func malformedDebriefIsDropped() throws {
        let json = #"{"structured_output":{"spoken":"s","detail":"d","debrief":"a change was made"}}"#
        let answer = try LookupRunner.parse(Data(json.utf8)).get()
        #expect(answer.debrief == nil)
        #expect(answer.spoken == "s")
    }

    /// The shape every look-up in the journal already has.
    @Test("a payload with no debrief decodes exactly as before — nil debrief, facts and terms unchanged")
    func payloadWithoutDebriefIsUnchanged() throws {
        let answer = try LookupRunner.parse(Data(envelope.utf8)).get()
        #expect(answer.debrief == nil)
        #expect(answer.spoken == "Four callers, all in CanvasCore.")
        #expect(answer.facts == "[]")
        #expect(answer.terms.isEmpty)
    }

    @Test("the schema declares debrief optional, with additionalProperties false on it and its children")
    func schemaDeclaresDebrief() throws {
        let schema = LookupRunner.schemaJSON
        let parsed = try JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let debrief = try #require(properties["debrief"] as? [String: Any])
        #expect(parsed?["required"] as? [String] == ["spoken", "detail"], "debrief is never required")
        #expect(debrief["additionalProperties"] as? Bool == false, "a renamed field must fail loudly")
        #expect(debrief["required"] as? [String] == ["background", "goal"])

        let children = try #require(debrief["properties"] as? [String: Any])
        for key in ["background", "goal", "changes", "figure", "verified", "notVerified"] {
            #expect(children[key] != nil, "the schema must declare \(key)")
        }
        let change = try #require((children["changes"] as? [String: Any])?["items"] as? [String: Any])
        #expect(change["additionalProperties"] as? Bool == false)
        #expect(change["required"] as? [String] == ["file", "why", "hunk"])
        let figure = try #require(children["figure"] as? [String: Any])
        #expect(figure["additionalProperties"] as? Bool == false)
    }

    // MARK: - Amendment: a review's findings ride on the debrief

    /// "review PR 22" produced a findings table and no explanation.
    @Test("findings decode with their severity, file, line and text, in the order given")
    func parsesDebriefFindings() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","debrief":{"background":"b","goal":"g",\
            "changes":[{"file":"f.swift","why":"w","hunk":"@@ -1 +1 @@"}],\
            "findings":[\
            {"severity":"high","file":"ConfirmationGate.swift","line":1290,"finding":"a disputed grade mints unconditionally"},\
            {"severity":"info","file":"README.md","finding":"the ticket id is not named"}]}}}
            """
        let debrief = try #require(try LookupRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.findings.map(\.severity) == [.high, .info])
        #expect(debrief.findings.first?.file == "ConfirmationGate.swift")
        #expect(debrief.findings.first?.line == 1290)
        #expect(debrief.findings.first?.finding == "a disputed grade mints unconditionally")
        #expect(debrief.findings.last?.line == nil, "a finding about a whole file has no line")
    }

    /// Same rule the changes already follow: half a finding is a severity with nothing under it, which reads
    /// as evidence and is not.
    @Test("a finding missing its severity, file or text is dropped and the rest of the debrief stands")
    func dropsMalformedFindings() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","debrief":{"background":"b","goal":"g",\
            "changes":[{"file":"f.swift","why":"w","hunk":"@@ -1 +1 @@"}],\
            "findings":[\
            {"severity":"catastrophic","file":"a.swift","finding":"a severity outside the four"},\
            {"file":"b.swift","finding":"no severity at all"},\
            {"severity":"low","finding":"no file"},\
            {"severity":"medium","file":"c.swift","finding":"the one that survives"}]}}}
            """
        let debrief = try #require(try LookupRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.findings.map(\.file) == ["c.swift"])
        #expect(debrief.changes.count == 1, "the document survives a dropped finding")
    }

    /// Every debrief written before this amendment, and every explanation that was never a review: no
    /// findings, and an empty list is an answer.
    @Test("a debrief with no findings key decodes with an empty findings list")
    func debriefWithoutFindingsIsEmpty() throws {
        let debrief = try #require(try LookupRunner.parse(Data(Self.debriefPayload.utf8)).get().debrief)
        #expect(debrief.findings.isEmpty)
    }

    @Test("the schema declares findings, with the four severities and additionalProperties false")
    func schemaDeclaresFindings() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let debrief = try #require((parsed?["properties"] as? [String: Any])?["debrief"] as? [String: Any])
        let children = try #require(debrief["properties"] as? [String: Any])
        let findings = try #require(children["findings"] as? [String: Any])
        #expect(debrief["required"] as? [String] == ["background", "goal"],
                "findings are never required — most changes are not reviews")
        let item = try #require(findings["items"] as? [String: Any])
        #expect(item["additionalProperties"] as? Bool == false)
        #expect(item["required"] as? [String] == ["severity", "file", "finding"])
        let severity = try #require((item["properties"] as? [String: Any])?["severity"] as? [String: Any])
        #expect(severity["enum"] as? [String] == ["high", "medium", "low", "info"])
    }

    /// Both runners send the same words — `structuredFieldsRules` is one constant for exactly that reason,
    /// and the debrief's contract — "on every run" rather than "when it is a change" — lives in it rather
    /// than in either prompt.
    @Test("the prompt says to fill the debrief on every run, in causal order, and never to invent evidence")
    func promptExplainsTheDebrief() {
        for prompt in [LookupRunner.prompt(for: request()), CodexRunner.prompt(for: request(verb: .codex))] {
            #expect(prompt.contains("debrief"))
            #expect(prompt.contains("it is filled on EVERY run"))
            #expect(prompt.contains("the thing that had to exist first comes first"))
            #expect(prompt.contains("what you ran or read and saw"))
            #expect(prompt.contains("what you did not check"))
            #expect(prompt.contains("never invent either"))
        }
    }

    /// The SUBJECT decides, never the verb.
    @Test("the prompt says the verb does not decide, and where a review's findings go")
    func promptFillsTheDebriefWhateverTheVerb() {
        for prompt in [LookupRunner.prompt(for: request()), CodexRunner.prompt(for: request(verb: .codex))] {
            #expect(prompt.contains("whatever the verb"))
            #expect(prompt.contains("review, explain, understand, walk through, check or summarise"))
            #expect(prompt.contains("findings"))
            #expect(prompt.contains("high, medium, low or info"))
            #expect(prompt.contains("the findings do not replace the rest of the debrief"))
        }
    }

    // MARK: -: complete — the agent can say a thread of questions is done

    /// The one field this ticket adds: `complete` decodes when the agent says it believes the questions it
    /// was given are fully answered.
    @Test("a debrief with complete true decodes")
    func parsesDebriefComplete() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","debrief":{"background":"b","goal":"g",\
            "changes":[{"file":"f.swift","why":"w","hunk":"@@ -1 +1 @@"}],\
            "complete":true}}}
            """
        let debrief = try #require(try LookupRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.complete == true)
    }

    /// Omitted by default — `nil`, not `false` — so every debrief written before this field existed decodes
    /// exactly as it did before.
    @Test("a debrief with no complete key decodes with complete nil")
    func debriefWithoutCompleteIsNil() throws {
        let debrief = try #require(try LookupRunner.parse(Data(Self.debriefPayload.utf8)).get().debrief)
        #expect(debrief.complete == nil)
    }

    @Test("the schema declares complete as an optional boolean with the exact closing rule")
    func schemaDeclaresComplete() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let debrief = try #require((parsed?["properties"] as? [String: Any])?["debrief"] as? [String: Any])
        let children = try #require(debrief["properties"] as? [String: Any])
        let complete = try #require(children["complete"] as? [String: Any])
        #expect(complete["type"] as? String == "boolean")
        #expect(complete["description"] as? String
                == "true only when you believe the questions you were given are fully answered "
                    + "and you have nothing more to add; omit otherwise")
        #expect(debrief["required"] as? [String] == ["background", "goal"], "complete is never required")
    }

    /// Both runners send the same words — `structuredFieldsRules` is one constant for exactly that reason.
    @Test("the prompt tells the agent when complete is true")
    func promptExplainsComplete() {
        for prompt in [LookupRunner.prompt(for: request()), CodexRunner.prompt(for: request(verb: .codex))] {
            #expect(prompt.contains(
                "true only when you believe the questions you were given are fully answered "
                    + "and you have nothing more to add"))
        }
    }

    @Test("the prompt says what facts and terms are for, and that empty is correct")
    func promptExplainsFactsAndTerms() {
        let prompt = LookupRunner.prompt(for: request())
        #expect(prompt.contains("facts"))
        #expect(prompt.contains("terms"))
        #expect(prompt.lowercased().contains("empty"), "an empty list is the right answer for a plain question")
        #expect(prompt.lowercased().contains("never invent") || prompt.lowercased().contains("do not invent"))
    }

    @Test("a payload missing `spoken` is incomplete, by name")
    func incompletePayload() {
        let json = #"{"structured_output":{"detail":"only detail"}}"#
        guard case let .failure(.payloadIncomplete(missing)) = LookupRunner.parse(Data(json.utf8)) else {
            Issue.record("expected payloadIncomplete"); return
        }
        #expect(missing == ["spoken"])
    }

    // MARK: - The run

    @Test("a run delivers the brief on stdin and returns the parsed answer")
    func runDeliversBriefAndParses() throws {
        let capture = FileManager.default.temporaryDirectory.appendingPathComponent("lookup-stdin-\(UUID()).txt").path
        let options = LookupRunner.Options(commandOverride: try fakeClaude(lines: [readingLine, envelope], captureFile: capture))
        let activity = ActivityBox()
        let result = LookupRunner.run(request(), options: options, onActivity: { activity.accept($0) })
        let answer = try result.get()
        #expect(answer.spoken == "Four callers, all in CanvasCore.")
        let lines = try String(contentsOfFile: capture, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(lines.first?.contains("\"initialize\"") == true, "the handshake goes first")
        let prompt = try #require(lines.count > 1 ? promptContent(inCapturedLine: lines[1]) : nil)
        #expect(prompt.contains("which files call ProcessRunner?"), "the brief travels on stdin, not argv")
        #expect(activity.lines == ["Reading README.md"],
                "the tool call is the feed; the result line is the answer, not activity")
    }

    @Test("onRawEvent sees the same lines as onActivity, unreduced, alongside it")
    func rawEventsAlongsideActivity() throws {
        let options = LookupRunner.Options(commandOverride: try fakeClaude(lines: [readingLine, envelope]))
        let raw = RawEventBox()
        let result = LookupRunner.run(request(), options: options, onRawEvent: { raw.accept($0) })
        _ = try result.get()
        #expect(raw.events.contains { if case .toolUse(_, "Read", _) = $0.kind { true } else { false } },
                "the tap keeps the tool_use block the activity reducer only turned into a sentence")
        #expect(raw.events.contains { if case .result = $0.kind { true } else { false } },
                "the result line reaches the tap too, not only `parse(_:)`'s own read of stdout")
    }

    // MARK: - Permission in real time

    /// A lookup is read-only by its prompt, not by a flag — the user's own `claude` settings still govern.
    @Test("a lookup opens the permission channel too — for auto's escalations, and inherit's refusals alike")
    func lookupInteractiveFlags() {
        let args = LookupRunner.arguments(for: request(), options: LookupRunner.Options())
        #expect(args.contains("--input-format") && args.contains("stream-json"))
        #expect(args.contains("--permission-prompt-tool") && args.contains("stdio"))
    }

    @Test("a non-zero exit is a stated failure carrying stderr")
    func nonZeroExit() throws {
        let options = LookupRunner.Options(commandOverride: try fakeClaude(lines: [], status: 3))
        guard case let .failure(.commandFailed(status, _)) = LookupRunner.run(request(), options: options) else {
            Issue.record("expected commandFailed"); return
        }
        #expect(status == 3)
    }

    // MARK: - A look-up dies on idleness, not on the wall clock

    /// The run this ticket exists for.
    @Test("a look-up that keeps reporting outlives an idle window many times shorter than it",
          .timeLimit(.minutes(1)))
    func chattyLookupOutlivesTheIdleWindow() throws {
        var options = LookupRunner.Options(
            commandOverride: try fakeClaude(lines: Array(repeating: readingLine, count: 8) + [envelope],
                                            paceSeconds: 0.5))
        options.idleTimeout = 1.5
        options.readerGrace = 1

        let answer = try LookupRunner.run(request(), options: options).get()
        #expect(answer.spoken == "Four callers, all in CanvasCore.",
                "a run that never went quiet was ended anyway")
    }

    /// And the other half: silence still ends a run, and the sentence the person hears names the rule that ended it.
    @Test("a look-up that goes quiet ends on silence, and says so in those words",
          .timeLimit(.minutes(1)))
    func silentLookupEndsOnSilence() throws {
        var options = LookupRunner.Options(commandOverride: try fakeClaude(lines: [envelope], sleepSeconds: 20))
        options.idleTimeout = 1.5
        options.readerGrace = 1

        guard case let .failure(failure) = LookupRunner.run(request(), options: options) else {
            Issue.record("expected a failure against a fixture that says nothing for 20s"); return
        }
        #expect(failure.spokenReason.contains("went quiet for"),
                "the reason must name idleness: \(failure.spokenReason)")
        #expect(!failure.spokenReason.contains("timed out"),
                "no run is reported against a wall clock any more: \(failure.spokenReason)")
    }

    /// A `claude -p` blocked inside a tool call cannot be told that tool failed — it reads stdin only for the
    /// permission request it is itself waiting on — so the only thing Canvas can do for the run the owner
    /// lost is not throw away what it had already found.
    @Test("what the agent had already said survives an idle end", .timeLimit(.minutes(1)))
    func partialAnswerSurvivesAnIdleEnd() throws {
        var options = LookupRunner.Options(
            commandOverride: try fakeClaude(lines: [assistantTextLine], paceSeconds: 20))
        options.idleTimeout = 1.5
        options.readerGrace = 1

        guard case let .failure(failure) = LookupRunner.run(request(), options: options) else {
            Issue.record("expected a failure against a fixture that goes quiet after one line"); return
        }
        #expect(failure.spokenReason.contains("here is what it had found"),
                "an idle end must hand back the partial, not discard it: \(failure.spokenReason)")
        #expect(failure.spokenReason.contains("The order book grew 24 percent year on year."),
                "the agent's own words, not a summary of them: \(failure.spokenReason)")
    }

    /// Two minutes of silence, and no total cap at all.
    @Test("a look-up runs on a two-minute idle window")
    func idleWindowDefault() {
        #expect(LookupRunner.Options().idleTimeout == 120)
    }

    @Test("a cancelled run reports cancelled, promptly", .timeLimit(.minutes(1)))
    func cancels() throws {
        var options = LookupRunner.Options(commandOverride: try fakeClaude(lines: [envelope], sleepSeconds: 20))
        options.idleTimeout = 30
        let token = ProcessRunner.CancelToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { token.cancel() }
        let started = Date()
        guard case .failure(.cancelled) = LookupRunner.run(request(), options: options, cancellation: token) else {
            Issue.record("expected cancelled"); return
        }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    // MARK: - A finished look-up ends when the agent finishes

    /// The bug, reproduced: Claude Code 2.1.260 finishes the turn and then holds its `result` until it next
    /// reads stdin.
    @Test("a run that withholds its result until stdin closes still answers, and says why it closed",
          .timeLimit(.minutes(1)))
    func endOfTurnClosesStdinWhenTheResultIsWithheld() throws {
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        var options = LookupRunner.Options(
            commandOverride: try fakeWithholdingClaude(
                before: [readingLine, structuredOutputCall, structuredOutputResult],
                result: envelope),
            channels: registry)
        options.idleTimeout = 20
        options.readerGrace = 2

        let started = Date()
        let result = LookupRunner.run(request(), options: options)
        let elapsed = Date().timeIntervalSince(started)

        let answer = try result.get()
        #expect(answer.spoken == "Four callers, all in CanvasCore.")
        #expect(elapsed < 10, "the run waited out its timeout for an agent that had already finished")
        #expect(traced.lines == ["lookup stdin closed run=\(runID.uuidString.lowercased()) reason=structured-output"],
                "one close, named by the signal that reached it first")
    }

    /// The result is on the stream and the child is still alive.
    @Test("a result printed on the stream is delivered within the grace, even when the child never exits",
          .timeLimit(.minutes(1)))
    func resultOnTheStreamIsDeliveredWithoutWaitingForExit() throws {
        var options = LookupRunner.Options(
            commandOverride: try fakeWithholdingClaude(
                before: [readingLine, structuredOutputCall, structuredOutputResult],
                result: envelope,
                exitsAfterResult: false),
            channels: AgentStdinRegistry())
        options.idleTimeout = 20
        options.readerGrace = 2

        let started = Date()
        let result = LookupRunner.run(request(), options: options)
        let elapsed = Date().timeIntervalSince(started)

        let answer = try result.get()
        #expect(answer.spoken == "Four callers, all in CanvasCore.")
        #expect(elapsed < 10, "returned on the result line, not on the idle window")
    }

    /// `.cancelled` only ever comes from the caller's `CancelToken`, which is a person stopping the run. A
    /// result that arrived inside the 2 s grace does not undo that — a stopped look-up must not still put an
    /// island on the board.
    @Test("a run stopped by the person reports cancelled, even with a result already on the stream",
          .timeLimit(.minutes(1)))
    func cancelBeatsACapturedResult() throws {
        let token = ProcessRunner.CancelToken()
        var options = LookupRunner.Options(
            commandOverride: try fakeWithholdingClaude(
                before: [readingLine, structuredOutputCall, structuredOutputResult],
                result: envelope,
                exitsAfterResult: false),
            channels: AgentStdinRegistry())
        options.idleTimeout = 20
        options.readerGrace = 2

        // Stopped the moment the result line is decoded — inside the grace, with the child still alive.
        let result = LookupRunner.run(request(), options: options, cancellation: token,
                                      onRawEvent: { event in
                                          if case .result = event.kind { token.cancel() }
                                      })
        guard case .failure(.cancelled) = result else {
            Issue.record("expected cancelled, got \(result)"); return
        }
    }

    @Test("a CLI that does hand over its result closes on the result, not on the grace timer",
          .timeLimit(.minutes(1)))
    func promptResultStillClosesTheConversation() throws {
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        let options = LookupRunner.Options(
            commandOverride: try fakeClaude(lines: [structuredOutputCall, structuredOutputResult, envelope]),
            channels: registry)

        _ = try LookupRunner.run(request(), options: options).get()
        #expect(traced.lines == ["lookup stdin closed run=\(runID.uuidString.lowercased()) reason=result"])
    }

    /// A refinement sent while the run is working reaches the agent as its next user message, and the run's
    /// answer is the turn that took it into account, not the turn that was already finishing.
    @Test("a message delivered mid-run reaches the agent and the run answers from the turn after it",
          .timeLimit(.minutes(1)))
    func messageDeliveredMidRunReachesTheAgent() throws {
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        let capture = FileManager.default.temporaryDirectory.appendingPathComponent("two-turn-\(UUID()).txt").path
        defer { try? FileManager.default.removeItem(atPath: capture) }
        let secondCall = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_2","name":"StructuredOutput","input":{"spoken":"Tests checked too.","detail":"d"}}]}}"#
        let secondResult = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_2","type":"tool_result","content":"Structured output provided successfully"}]}}"#
        let secondEnvelope = #"{"type":"result","subtype":"success","session_id":"abc","is_error":false,"structured_output":{"spoken":"Tests checked too.","detail":"The tests were checked as well."}}"#
        var options = LookupRunner.Options(
            commandOverride: try fakeTwoTurnClaude(
                captureFile: capture,
                firstTurn: [structuredOutputCall, structuredOutputResult, envelope],
                secondTurn: [secondCall, secondResult, secondEnvelope]),
            channels: registry)
        options.idleTimeout = 20
        options.readerGrace = 2
        let req = request()
        let delivered = DeliveredOnce()

        let result = LookupRunner.run(req, options: options, onRawEvent: { event in
            guard case let .toolUse(_, name, _) = event.kind, name == "Read", delivered.claim() else { return }
            #expect(registry.deliver("also check the tests", toSessionID: req.sessionID))
        })

        let answer = try result.get()
        #expect(answer.spoken == "Tests checked too.", "the answer is the turn that read the message")
        let received = (try? String(contentsOfFile: capture, encoding: .utf8)) ?? ""
        #expect(received.contains("also check the tests"), "the agent never received the message")
        #expect(!registry.isOpen(req.sessionID))
    }

    /// The structured-output turn end and its result, with an optional `queued_turn_count`, for the fold
    /// fixtures below.
    private static func turnLines(id: String, spoken: String, queued: Int?) -> [String] {
        let count = queued.map { #","queued_turn_count":\#($0)"# } ?? ""
        return [
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"StructuredOutput","input":{"spoken":"\#(spoken)","detail":"d"}}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"\#(id)","type":"tool_result","content":"Structured output provided successfully"}]}}"#,
            #"{"type":"result","subtype":"success","session_id":"abc","is_error":false\#(count),"structured_output":{"spoken":"\#(spoken)","detail":"The detail."}}"#,
        ]
    }

    /// Runs a two-turn fixture with one message delivered on the first tool call, and returns the answer and
    /// how long it took.
    private func runDelivering(firstTurn: [String], secondTurn: [String],
                               foldGrace: TimeInterval = 15, secondTurnDelay: Int = 0,
                               withheldLast: String? = nil) throws -> (LookupAnswer, TimeInterval) {
        let registry = AgentStdinRegistry()
        let capture = FileManager.default.temporaryDirectory.appendingPathComponent("fold-\(UUID()).txt").path
        defer { try? FileManager.default.removeItem(atPath: capture) }
        var options = LookupRunner.Options(
            commandOverride: try fakeTwoTurnClaude(captureFile: capture, firstTurn: firstTurn, secondTurn: secondTurn,
                                                   secondTurnDelay: secondTurnDelay, withheldLast: withheldLast),
            channels: registry)
        options.idleTimeout = 20
        options.readerGrace = 2
        options.foldedTurnGrace = foldGrace
        let req = request()
        let delivered = DeliveredOnce()
        let started = Date()
        let result = LookupRunner.run(req, options: options, onRawEvent: { event in
            guard case let .toolUse(_, name, _) = event.kind, name == "Read", delivered.claim() else { return }
            _ = registry.deliver("yes", toSessionID: req.sessionID)
        })
        return (try result.get(), Date().timeIntervalSince(started))
    }

    /// Claude 2.1.288 folds a send queued mid-turn into the running turn: one result, `queued_turn_count: 0`.
    @Test("a delivered message folded into the running turn ends the run on its one result",
          .timeLimit(.minutes(1)))
    func foldedMessageEndsOnItsResult() throws {
        let (answer, elapsed) = try runDelivering(
            firstTurn: Self.turnLines(id: "t1", spoken: "Folded answer.", queued: 0), secondTurn: [])
        #expect(answer.spoken == "Folded answer.")
        #expect(elapsed < 10, "the folded result was not taken; the run waited for its idle window")
    }

    @Test("a result that says a queued turn follows is not the answer; the next one is",
          .timeLimit(.minutes(1)))
    func queuedTurnCountDecidesTheAnswer() throws {
        let (answer, _) = try runDelivering(
            firstTurn: Self.turnLines(id: "t1", spoken: "First.", queued: 1),
            secondTurn: Self.turnLines(id: "t2", spoken: "Second.", queued: 0))
        #expect(answer.spoken == "Second.")
    }

    /// Without the field, an unclaimed result followed by nothing is taken after `foldedTurnGrace`.
    @Test("with no queued_turn_count, an unclaimed result with nothing after it is taken after the grace",
          .timeLimit(.minutes(1)))
    func unclaimedResultIsTakenAfterTheGrace() throws {
        let (answer, elapsed) = try runDelivering(
            firstTurn: Self.turnLines(id: "t1", spoken: "Only answer.", queued: nil), secondTurn: [],
            foldGrace: 1)
        #expect(answer.spoken == "Only answer.")
        #expect(elapsed < 10)
    }

    /// The live probe (Claude 2.1.288, Haiku, `--json-schema`, 3 Oct): a message sent mid-tool is folded into
    /// the running turn.
    @Test("the probed fold: one result with queued_turn_count 0 is final at once and closes stdin",
          .timeLimit(.minutes(1)))
    func probedFoldIsFinalAtOnce() throws {
        let text = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"TASK DONE BANANA"}]}}"#
        let enforce = #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[structured-output-enforce] You MUST call the StructuredOutput tool to complete this request."}]}}"#
        let call = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_p","name":"StructuredOutput","input":{"spoken":"Banana.","detail":"d"}}]}}"#
        let result = #"{"type":"result","subtype":"success","session_id":"abc","is_error":false,"num_turns":4,"queued_turn_count":0,"structured_output":{"spoken":"Banana.","detail":"TASK DONE BANANA"}}"#
        let (answer, elapsed) = try runDelivering(firstTurn: [text, enforce, call, result], secondTurn: [],
                                                  foldGrace: 30)
        #expect(answer.spoken == "Banana.")
        #expect(elapsed < 8, "the folded result was not taken at once")
    }

    /// Re-review 1: with `queued_turn_count` reported, the next turn can take longer than the fold grace to
    /// say anything (a thinking block). The grace must not claim the first turn's result.
    @Test("a reported queued turn is waited for even past the fold grace", .timeLimit(.minutes(1)))
    func reportedQueuedTurnIsNotCutByTheGrace() throws {
        let (answer, _) = try runDelivering(
            firstTurn: Self.turnLines(id: "t1", spoken: "First.", queued: 1),
            secondTurn: Self.turnLines(id: "t2", spoken: "Second.", queued: 0),
            foldGrace: 1, secondTurnDelay: 3)
        #expect(answer.spoken == "Second.")
    }

    /// Re-review 2: once the queued turn has started, the run owes nothing, so the last turn's
    /// structured-output end closes stdin and the CLI's withheld result arrives.
    @Test("the last turn after a delivered message still ends on its structured output",
          .timeLimit(.minutes(1)))
    func lastTurnClosesAfterADeliveredMessage() throws {
        let second = Self.turnLines(id: "t2", spoken: "Second.", queued: 0)
        let (answer, elapsed) = try runDelivering(
            firstTurn: Self.turnLines(id: "t1", spoken: "First.", queued: 1),
            secondTurn: Array(second.prefix(2)), withheldLast: second[2])
        #expect(answer.spoken == "Second.")
        #expect(elapsed < 10, "the run waited for its idle window")
    }

    /// Final review: the fold grace refuses only a delivery made after it was armed, and the start of a turn
    /// clears only the sends it picked up.
    @Test("delivery marks: two folded sends can still be claimed; a later send is never cleared")
    func deliveryMarks() {
        let registry = AgentStdinRegistry()
        registry.register(ProcessRunner.StdinChannel(), for: "s")
        #expect(registry.deliver("one", toSessionID: "s"))
        #expect(registry.deliver("two", toSessionID: "s"))
        #expect(registry.settleResult(sessionID: "s", queuedTurnCount: nil) == .continues)
        let mark = registry.deliveryMark("s")
        #expect(registry.claimFoldedAnswer("s", since: mark), "two folded sends left the run unclaimable")

        let later = AgentStdinRegistry()
        later.register(ProcessRunner.StdinChannel(), for: "t")
        #expect(later.deliver("one", toSessionID: "t"))
        #expect(later.settleResult(sessionID: "t", queuedTurnCount: nil) == .continues)
        let resultMark = later.deliveryMark("t")
        #expect(later.deliver("two", toSessionID: "t"))
        later.turnStarted("t", since: resultMark)
        #expect(later.owesTurn("t"), "the start of a turn cleared a send made after its result")
        #expect(!later.claimFoldedAnswer("t", since: resultMark), "a send after the grace was armed must win")
    }

    /// The race from review: a message delivered after the run's answer is claimed would be reported
    /// delivered and never read.
    @Test("a message cannot be delivered once the run's answer is claimed")
    func noDeliveryAfterTheAnswerIsClaimed() {
        let registry = AgentStdinRegistry()
        registry.register(ProcessRunner.StdinChannel(), for: "s")
        #expect(registry.deliver("first", toSessionID: "s"))
        #expect(registry.settleResult(sessionID: "s", queuedTurnCount: 0) == .final)
        #expect(!registry.deliver("too late", toSessionID: "s"))
        let other = AgentStdinRegistry()
        other.register(ProcessRunner.StdinChannel(), for: "t")
        #expect(other.settleResult(sessionID: "t", queuedTurnCount: nil) == .final)
        #expect(!other.deliver("too late", toSessionID: "t"))
    }

    @Test("a Codex brief handed to the Claude runner is refused, never run as Claude")
    func codexRefusedByClaudeRunner() throws {
        let options = LookupRunner.Options(commandOverride: try fakeClaude(lines: [envelope]))
        guard case .failure(.wrongRunner(.codex)) = LookupRunner.run(request(verb: .codex), options: options) else {
            Issue.record("expected wrongRunner"); return
        }
    }

    @Test("a missing binary is named for the harness that needed it")
    func binaryNotFoundNamesTheHarness() {
        #expect(LookupFailure.binaryNotFound(.claude).spokenReason
                == "the Claude command is not installed where Bicycle looks for it")
        #expect(LookupFailure.binaryNotFound(.codex).spokenReason
                == "the Codex command is not installed where Bicycle looks for it")
    }

    @Test("a Codex run with no codex binary says codex, not claude")
    func codexBinaryNotFoundSaysCodex() {
        let options = CodexRunner.Options(candidateBinaries: ["/nonexistent/codex-\(UUID())"])
        let request = LookupRequest(runID: UUID(), brief: "q", cwd: "/tmp", parentSessionID: nil, verb: .codex)
        guard case let .failure(failure) = CodexRunner.run(request, options: options) else {
            Issue.record("expected a failure"); return
        }
        #expect(failure == .binaryNotFound(.codex))
        #expect(failure.spokenReason.contains("Codex command"))
    }

    @Test("every failure has a spoken reason a person can act on")
    func everyFailureSpeaks() {
        let failures: [LookupFailure] = [
            .binaryNotFound(.claude), .binaryNotFound(.codex), .launchFailed("x"), .commandFailed(status: 1, stderr: "e"),
            .commandFailedExplained(status: 1, stderr: "e", reason: "a stated reason"), .idle(seconds: 120, partial: nil),
            .idle(seconds: 120, partial: "half an answer"),
            .incompleteOutput, .envelopeUnparseable("snip"), .payloadIncomplete(missing: ["spoken"]),
            .agentError("m"), .cancelled, .wrongRunner(.codex), .harnessUnavailable("stub"),
        ]
        for failure in failures {
            #expect(!failure.spokenReason.isEmpty, "\(failure)")
            #expect(!failure.spokenReason.contains("{"), "no JSON in a sentence for the ear: \(failure)")
        }
    }

    // MARK: -: units, the agent's report for the screen

    /// One unit of every kind in one payload, so the eight shapes are pinned together rather than one test at a time.
    private static let unitsPayload = """
        {"type":"result","structured_output":{"spoken":"s","detail":"d","units":[\
        {"kind":"claim","title":"The chain is the system","body":"Every turn walks one chain of processors.",\
        "evidence":["Sources/CanvasMac/VoicePipelineFactory.swift:40"],"why_shown":"the whole answer hangs on it"},\
        {"kind":"structure","title":"The processor chain","why_shown":"which parts exist and what travels",\
        "evidence":["Sources/CanvasMac/VoicePipelineFactory.swift"],\
        "nodes":[{"id":"mic","label":"Microphone","detail":"audio in"},{"id":"asr","label":"Transcriber"}],\
        "edges":[{"from":"mic","to":"asr","carries":"buffered audio"}]},\
        {"kind":"sequence","title":"One turn","why_shown":"the order in time",\
        "participants":["Microphone","Transcriber"],\
        "messages":[{"from":"Microphone","to":"Transcriber","label":"buffered audio","duration":"40 ms"}]},\
        {"kind":"steps","title":"How a turn runs","why_shown":"it runs in a fixed order",\
        "items":["Audio arrives","Words come out"]},\
        {"kind":"table","title":"The six test targets","why_shown":"they are compared",\
        "columns":["Target","Files"],"rows":[["RunnerTests","12"],["SessionTests","31"]]},\
        {"kind":"chart","title":"Suite run times","why_shown":"real numbers across categories",\
        "columns":["Suite","Seconds"],"rows":[["Parser",94],["Network",61]]},\
        {"kind":"term","title":"processor","body":"One stage of the chain.","why_shown":"the reader would stop on it"},\
        {"kind":"caveat","title":"Not read","body":"The Codex lane was not opened.","why_shown":"a limit on the answer"}]}}
        """

    @Test("a unit of every kind decodes with the fields that kind carries, in the order given")
    func parsesUnitsOfEveryKind() throws {
        let units = try LookupRunner.parse(Data(Self.unitsPayload.utf8)).get().units
        #expect(units.map(\.kind) == [.claim, .structure, .sequence, .steps, .table, .chart, .term, .caveat])

        let claim = units[0]
        #expect(claim.title == "The chain is the system")
        #expect(claim.body == "Every turn walks one chain of processors.")
        #expect(claim.evidence == ["Sources/CanvasMac/VoicePipelineFactory.swift:40"])
        #expect(claim.whyShown == "the whole answer hangs on it")

        let structure = units[1]
        #expect(structure.nodes == [LookupDebrief.Node(id: "mic", label: "Microphone", detail: "audio in"),
                                    LookupDebrief.Node(id: "asr", label: "Transcriber")])
        #expect(structure.edges == [LookupDebrief.Edge(from: "mic", to: "asr", carries: "buffered audio")])

        let sequence = units[2]
        #expect(sequence.participants == ["Microphone", "Transcriber"])
        #expect(sequence.messages == [LookupDebrief.Message(
            from: "Microphone", to: "Transcriber", label: "buffered audio", duration: "40 ms")])

        #expect(units[3].items == ["Audio arrives", "Words come out"])

        let table = units[4]
        #expect(table.columns == ["Target", "Files"])
        #expect(table.rows == [["RunnerTests", "12"], ["SessionTests", "31"]])

        // A chart's numbers arrive as JSON numbers and reach the author as the strings a `Series` is written
        // from — the alternative is a row that silently loses its value because it was not quoted.
        let chart = units[5]
        #expect(chart.columns == ["Suite", "Seconds"])
        #expect(chart.rows == [["Parser", "94"], ["Network", "61"]])

        #expect(units[6].title == "processor")
        #expect(units[6].body == "One stage of the chain.")
        #expect(units[7].kind == .caveat)
        #expect(units[7].body == "The Codex lane was not opened.")
    }

    /// A kind outside the eight is dropped, never thrown: the rest of the report is still a report, and a
    /// failed parse would lose an answer over one block nobody could have drawn anyway.
    @Test("a unit with an unknown kind is dropped and the rest of the report stands")
    func dropsUnitsWithUnknownKind() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"diagram","title":"something we have no component for"},\
            {"kind":"claim","title":"the one that survives","body":"b"},\
            {"title":"no kind at all"},\
            {"kind":"claim"}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        #expect(units.map(\.title) == ["the one that survives"])
    }

    @Test("a payload with no units decodes with an empty report")
    func payloadWithoutUnitsIsEmpty() throws {
        #expect(try LookupRunner.parse(Data(envelope.utf8)).get().units.isEmpty)
    }

    // MARK: -: the loop unit, a figure played frame by frame

    /// The ninth kind.
    @Test("a loop unit decodes with the figure it plays and its frames, in order")
    func parsesALoopUnit() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"structure","title":"Where the 340 ms goes","nodes":[{"id":"dns","label":"DNS"}],\
            "edges":[{"from":"dns","to":"cdn","carries":"the address"}]},\
            {"kind":"loop","title":"One request, hop by hop","shape":"elapsed",\
            "figure":"Where the 340 ms goes","why_shown":"the reader can say which hop to attack",\
            "frames":[\
            {"caption":"The browser builds the request.","lit_nodes":["browser"],"lit_edges":[],"readout":"t = 0 ms"},\
            {"caption":"DNS answers.","lit_nodes":["dns"],"lit_edges":["browser>dns"],"readout":"t = 15 ms"},\
            {"caption":"The database is where the time goes.","lit_nodes":["db"],"lit_edges":["cache>db"],"readout":"t = 340 ms"}]}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        #expect(units.map(\.kind) == [.structure, .loop])

        let loop = units[1]
        #expect(loop.figure == "Where the 340 ms goes")
        #expect(loop.shape == .elapsed)
        #expect(loop.frames.count == 3)
        #expect(loop.frames[0] == LookupUnit.Frame(
            caption: "The browser builds the request.", litNodes: ["browser"], litEdges: [], readout: "t = 0 ms"))
        #expect(loop.frames[1] == LookupUnit.Frame(
            caption: "DNS answers.", litNodes: ["dns"], litEdges: ["browser>dns"], readout: "t = 15 ms"))
        #expect(loop.frames[2].caption == "The database is where the time goes.")
        #expect(loop.frames[2].litEdges == ["cache>db"])
        #expect(loop.frames[2].readout == "t = 340 ms")

        // Every other kind carries no loop fields at all.
        #expect(units[0].figure == nil)
        #expect(units[0].frames.isEmpty)
    }

    /// A frame the researcher sent no `carries` on is a frame where nothing moves, which is `""`, never nil.
    @Test("a loop frame decodes carries, and defaults it to empty")
    func frameDecodesCarries() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"structure","title":"F","why_shown":"w","nodes":[{"id":"a","label":"A"}],"edges":[]},\
            {"kind":"loop","title":"L","why_shown":"w","figure":"F","frames":[\
            {"caption":"c1","lit_nodes":["a"],"carries":"chunk #1, 126 chars"},\
            {"caption":"c2"}]}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        let loop = try #require(units.first { $0.kind == .loop })
        #expect(loop.frames[0].carries == "chunk #1, 126 chars")
        #expect(loop.frames[1].carries == "")
    }

    /// The schema is where the researcher learns the key exists at all, and a frame's properties are
    /// `additionalProperties: false`, so a `carries` the schema does not declare is a `carries` the agent may
    /// not send.
    @Test("the schema declares carries on a frame, in the unit and in a variant")
    func schemaDeclaresFrameCarries() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let units = try #require(properties["units"] as? [String: Any])
        let item = try #require(units["items"] as? [String: Any])
        let children = try #require(item["properties"] as? [String: Any])

        func frameKeys(_ frames: Any?) throws -> [String: Any] {
            let frames = try #require(frames as? [String: Any])
            let frame = try #require(frames["items"] as? [String: Any])
            return try #require(frame["properties"] as? [String: Any])
        }

        let unitFrame = try frameKeys(children["frames"])
        let carries = try #require(unitFrame["carries"] as? [String: Any])
        #expect(carries["type"] as? String == "string")
        let description = try #require(carries["description"] as? String)
        #expect(description.contains("The thing in flight at this frame, as data"))

        let variants = try #require(children["variants"] as? [String: Any])
        let variant = try #require(variants["items"] as? [String: Any])
        let variantKeys = try #require(variant["properties"] as? [String: Any])
        let variantFrame = try frameKeys(variantKeys["frames"])
        #expect(variantFrame["carries"] != nil, "a variant's frames declare carries too")
    }

    /// The rule that makes the researcher fill it: naming the key is not enough, the sentence has to say the
    /// value is real data from the input the walk follows.
    @Test("the rules say what a frame's carries names")
    func promptExplainsFrameCarries() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("`carries` names the thing in flight"))
        #expect(rules.contains("from the real input the walk follows"))
        #expect(LookupRunner.prompt(for: request()).contains("`carries` names the thing in flight"))
    }

    /// A question about what something can do is answered by a report that states the boundary, not by a
    /// description of the happy path: what it accepts, what it refuses, and what would have to change.
    @Test("the rules say how a capability question is answered")
    func promptAnswersCapabilityQuestions() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("When the question is about a capability"))
        #expect(rules.contains("what it accepts"))
        #expect(rules.contains("what it refuses"))
        #expect(rules.contains("what would have to change to extend it"))
        #expect(LookupRunner.prompt(for: request()).contains("When the question is about a capability"))
    }

    /// A loop the island cannot play — no figure named, or one frame — is KEPT and traced.
    @Test("a loop with no figure or fewer than two frames is kept and traced")
    func keepsAnUnplayableLoop() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"loop","title":"No figure named","frames":[\
            {"caption":"one","lit_nodes":[],"lit_edges":[],"readout":""},\
            {"caption":"two","lit_nodes":[],"lit_edges":[],"readout":""}]},\
            {"kind":"loop","title":"One frame only","figure":"A figure","frames":[\
            {"caption":"one","lit_nodes":[],"lit_edges":[],"readout":""}]}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        #expect(units.map(\.title) == ["No figure named", "One frame only"])
        #expect(units[0].figure == nil)
        #expect(units[1].frames.count == 1)
    }

    /// The researcher is told when to send one and what it may name.
    @Test("the prompt says when to send a loop and that its ids come from the figure")
    func promptExplainsTheLoopUnit() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("`loop`"))
        #expect(rules.contains("lit_nodes"))
        #expect(rules.contains("three to eight"))
        #expect(rules.contains("the loop's figure unit is still sent as its own unit"))
    }

    // MARK: -: predict, the question asked before the unit is shown

    /// One unit in a report may carry a question the reader answers BEFORE that unit is shown — a number or
    /// an outcome they are likely to have wrong.
    @Test("a unit's predict decodes with its question, its choices, the answer and the why")
    func parsesAPredict() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"claim","title":"What a positive result is worth",\
            "body":"100 true positives against 495 false ones.",\
            "predict":{"question":"Out of everyone who tests positive, what share actually has it?",\
            "choices":["About 1 in 2","About 1 in 6","About 1 in 20"],\
            "answer":"About 1 in 6",\
            "why":"100 true positives against 495 false ones is about 17 in 100."}}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        let predict = try #require(units.first?.predict)
        #expect(predict == LookupUnit.Predict(
            question: "Out of everyone who tests positive, what share actually has it?",
            choices: ["About 1 in 2", "About 1 in 6", "About 1 in 20"],
            answer: "About 1 in 6",
            why: "100 true positives against 495 false ones is about 17 in 100."))
    }

    /// The common case, and the one that must stay exactly as it was: most units carry no question at all.
    @Test("a unit with no predict has none")
    func aUnitWithoutPredictHasNone() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"claim","title":"No question here","body":"b"}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        #expect(units.count == 1)
        #expect(units[0].predict == nil)
    }

    /// A reveal whose right answer is not one of the buttons cannot be answered correctly, and one choice is
    /// not a guess.
    @Test("a predict whose answer is not among its choices, or with fewer than two, is dropped and the unit kept")
    func dropsAnUnanswerablePredict() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"claim","title":"Answer not offered","body":"b",\
            "predict":{"question":"q","choices":["one","two"],"answer":"three","why":"w"}},\
            {"kind":"claim","title":"Only one choice","body":"b",\
            "predict":{"question":"q","choices":["one"],"answer":"one","why":"w"}}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        #expect(units.map(\.title) == ["Answer not offered", "Only one choice"])
        #expect(units[0].predict == nil)
        #expect(units[1].predict == nil)
    }

    /// The schema is where the researcher learns the four keys, and the one place "at most one in the whole
    /// report" can be said next to the field it is about.
    @Test("the schema declares predict on a unit, with its question, choices, answer and why")
    func schemaDeclaresPredict() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let units = try #require(properties["units"] as? [String: Any])
        let item = try #require(units["items"] as? [String: Any])
        let children = try #require(item["properties"] as? [String: Any])
        let predict = try #require(children["predict"] as? [String: Any])
        #expect(predict["type"] as? String == "object")
        #expect(predict["additionalProperties"] as? Bool == false)
        let keys = try #require(predict["properties"] as? [String: Any])
        for key in ["question", "choices", "answer", "why"] {
            #expect(keys[key] != nil, "the schema must declare predict.\(key)")
        }
        #expect(predict["required"] as? [String] == ["question", "choices", "answer", "why"])
        let description = try #require(predict["description"] as? String)
        #expect(description.contains("at most one in the whole report"))
        #expect(description.contains("likely to have wrong"))
    }

    /// The two sentences that keep a reveal from becoming a quiz on every block: one per report, and only
    /// where a wrong guess is likely.
    @Test("the prompt asks for at most one predict, and only where the reader is likely wrong")
    func promptExplainsPredict() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("`predict`"))
        #expect(rules.contains("at most one"))
        #expect(rules.contains("likely to have wrong"))
        #expect(rules.contains("The unit it rides on is the one it gates"))
    }

    @Test("the schema declares units optional, with the eight kinds and additionalProperties false on each")
    func schemaDeclaresUnits() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let units = try #require(properties["units"] as? [String: Any])
        #expect(parsed?["required"] as? [String] == ["spoken", "detail"], "units are never required")
        #expect(units["type"] as? String == "array")

        let item = try #require(units["items"] as? [String: Any])
        #expect(item["additionalProperties"] as? Bool == false)
        #expect(item["required"] as? [String] == ["kind", "title"])
        let children = try #require(item["properties"] as? [String: Any])
        let kind = try #require(children["kind"] as? [String: Any])
        #expect(kind["enum"] as? [String] == LookupUnit.Kind.allCases.map(\.rawValue))
        // The same reasoning one field over: a shape the island's author does not know is a form it cannot pick.
        let shape = try #require(children["shape"] as? [String: Any])
        #expect(shape["enum"] as? [String] == LookupUnit.Shape.allCases.map(\.rawValue))
        for key in ["title", "body", "evidence", "why_shown", "shape", "instance", "leaves_out",
                    "nodes", "edges", "participants", "messages", "items", "columns", "rows",
                    "figure", "frames"] {
            #expect(children[key] != nil, "the schema must declare \(key)")
        }
    }

    /// Both runners send the same words, for the reason `structuredFieldsRules` is one constant: the author
    /// downstream lays out whatever is in `units`, and an agent told one thing by `claude` and another by
    /// `codex` would produce two different islands for the same question.
    @Test("the prompt says what a unit is, what each kind carries, and when not to send one")
    func promptExplainsUnits() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("`units` is your report for the screen"))
        // The report comes FIRST.
        let unitsAt = try? #require(rules.range(of: "`units` is your report for the screen")).lowerBound
        let factsAt = try? #require(rules.range(of: "Two more fields, both optional")).lowerBound
        #expect(unitsAt != nil && factsAt != nil && unitsAt! < factsAt!,
                "the units paragraph comes before the facts paragraph")

        // Each kind, and what it carries.
        for kind in LookupUnit.Kind.allCases {
            #expect(rules.contains("`\(kind.rawValue)`"), "the prompt must name the \(kind.rawValue) kind")
        }
        #expect(rules.contains("`evidence` (file paths with line numbers you actually read)"))
        #expect(rules.contains("`why_shown` (one line)"))
        // What NOT to send, which is the half a model gets wrong: it fills an optional array it reads as a
        // field it is being graded on.
        #expect(rules.contains("counts of files, targets or dependencies are not units unless they were asked for"))
        #expect(rules.contains("a `structure` or a `sequence` is almost always the first unit after the `claim`"))
        #expect(rules.contains("Draw only nodes, edges, participants and messages you actually read in the code"))
        // And the demotion of the two older channels.
        #expect(rules.contains("Prefer `units` of kind `table` and `term` over `facts` and `terms`"))
        // The three facts the author needs to pick a form, and what `why_shown` is actually for.
        #expect(rules.contains("`shape`"))
        #expect(rules.contains("`instance`"))
        #expect(rules.contains("`leaves_out`"))
        #expect(rules.contains("after this the reader can"))

        for prompt in [LookupRunner.prompt(for: request()), CodexRunner.prompt(for: request(verb: .codex))] {
            #expect(prompt.contains("`units` is your report for the screen"),
                    "both runners send the same words about units")
        }
    }

    // MARK: -: altitude, both figures, no inventories

    /// Each sentence pinned here forbids one of those.
    @Test("the prompt caps an overview at six nodes, asks for both figures, and forbids inventories")
    func promptSetsAltitudeAndForbidsInventories() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("Match the altitude the person asked for."))
        #expect(rules.contains("a `structure` has at most six nodes"))
        #expect(rules.contains("A `structure` never has more than twelve nodes."))
        #expect(rules.contains("send both a `structure` (what exists and what moves between the parts) and a `sequence`"))
        #expect(rules.contains("Never send an inventory"))
        #expect(rules.contains("not as the names of the code that does it"))
        // The new sentences sit in the units paragraph, before `facts`.
        let altitudeAt = rules.range(of: "Match the altitude")?.lowerBound
        let factsAt = rules.range(of: "Two more fields, both optional")?.lowerBound
        #expect(altitudeAt != nil && factsAt != nil && altitudeAt! < factsAt!)
    }

    @Test("the schema caps a unit's nodes at twelve and still parses")
    func schemaCapsUnitNodes() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let units = try #require(properties["units"] as? [String: Any])
        let item = try #require(units["items"] as? [String: Any])
        let children = try #require(item["properties"] as? [String: Any])
        let nodes = try #require(children["nodes"] as? [String: Any])
        #expect(nodes["maxItems"] as? Int == 12)
        // The debrief's flow figure is a different object and is not capped here.
        let debrief = try #require(properties["debrief"] as? [String: Any])
        let figure = try #require((debrief["properties"] as? [String: Any])?["figure"] as? [String: Any])
        let flowNodes = try #require((figure["properties"] as? [String: Any])?["nodes"] as? [String: Any])
        #expect(flowNodes["maxItems"] == nil)
    }

    // MARK: -: shape, one real instance, and what the picture leaves out

    /// The three facts R1 adds to a unit.
    @Test("a unit carrying shape, instance and leaves_out decodes all three")
    func parsesUnitShapeInstanceAndLeavesOut() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"sequence","title":"One turn","shape":"elapsed",\
            "instance":"The question asked at 11:02; its trace is logs/turn-1.json; \
            the transcriber took 185 ms and the author 2.1 s.",\
            "leaves_out":"The retry the transcriber does when the first buffer is empty."}]}}
            """
        let unit = try #require(try LookupRunner.parse(Data(json.utf8)).get().units.first)
        #expect(unit.shape == .elapsed)
        #expect(unit.instance?.contains("logs/turn-1.json") == true)
        #expect(unit.leavesOut == "The retry the transcriber does when the first buffer is empty.")
    }

    /// Every unit written before this ticket sends none of the three, and an absent field is absent rather
    /// than empty.
    @Test("a unit that sends none of the three decodes them as absent")
    func unitWithoutTheNewFieldsDecodesThemAsNil() throws {
        let unit = try #require(try LookupRunner.parse(Data(Self.unitsPayload.utf8)).get().units.first)
        #expect(unit.shape == nil)
        #expect(unit.instance == nil)
        #expect(unit.leavesOut == nil)
    }

    /// A shape outside the eight is not a unit nobody can draw — the kind already said what to draw.
    @Test("a shape outside the eight is dropped and the unit stands")
    func unknownShapeKeepsTheUnit() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"claim","title":"the one that survives","body":"b","shape":"hologram"}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        #expect(units.map(\.title) == ["the one that survives"])
        #expect(units.first?.shape == nil)
    }

    @Test("the schema declares shape with its eight values, instance and leaves_out")
    func schemaDeclaresShapeInstanceAndLeavesOut() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let units = try #require(properties["units"] as? [String: Any])
        let item = try #require(units["items"] as? [String: Any])
        let children = try #require(item["properties"] as? [String: Any])
        let shape = try #require(children["shape"] as? [String: Any])
        #expect(shape["enum"] as? [String] == LookupUnit.Shape.allCases.map(\.rawValue))
        #expect(children["instance"] != nil)
        #expect(children["leaves_out"] != nil)
        #expect(item["required"] as? [String] == ["kind", "title"],
                "none of the three is ever required")
    }

    /// The researcher is told the three in the same paragraph as the units, and told what `why_shown` is for
    /// — what the reader can DO after seeing the unit, not that a number exists.
    @Test("the prompt asks for a shape, an instance read from a trace, and what the picture leaves out")
    func promptExplainsShapeInstanceAndLeavesOut() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("`shape`"))
        for shape in LookupUnit.Shape.allCases {
            #expect(rules.contains("`\(shape.rawValue)`"), "the prompt must name the \(shape.rawValue) shape")
        }
        #expect(rules.contains("`leaves_out`"))
        #expect(rules.contains("`instance`"))
        #expect(rules.contains("never estimated"))
        #expect(rules.contains("after this the reader can say where a three-minute answer spends its time"))
        #expect(rules.contains("a table row, not a figure"))
        // The new sentences sit in the units paragraph, before `facts`.
        let shapeAt = rules.range(of: "`shape`")?.lowerBound
        let factsAt = rules.range(of: "Two more fields, both optional")?.lowerBound
        #expect(shapeAt != nil && factsAt != nil && shapeAt! < factsAt!)
    }


    // MARK: -: variants, two to four named states of one figure

    /// A researcher asked for several ways of doing one thing has two ways to answer: several units, or one
    /// figure the reader can switch.
    @Test("a structure and a sequence decode their variants, each with the arrays its kind carries")
    func parsesUnitVariants() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"structure","title":"How the answer is drawn","shape":"alternatives",\
            "nodes":[{"id":"voice","label":"Voice model"},{"id":"author","label":"Author"}],\
            "edges":[{"from":"voice","to":"author","carries":"the report"}],\
            "variants":[\
            {"name":"Claude route",\
            "nodes":[{"id":"voice","label":"Voice model"},{"id":"author","label":"Author"}],\
            "edges":[{"from":"voice","to":"author","carries":"the report"}]},\
            {"name":"Custom endpoint",\
            "nodes":[{"id":"voice","label":"Voice model"},{"id":"author","label":"Author"},\
            {"id":"endpoint","label":"Custom endpoint","detail":"the route the user picked"}],\
            "edges":[{"from":"voice","to":"endpoint","carries":"the brief"},\
            {"from":"endpoint","to":"author","carries":"the report"}]}]},\
            {"kind":"sequence","title":"One turn","shape":"removal",\
            "participants":["Microphone","Transcriber"],\
            "messages":[{"from":"Microphone","to":"Transcriber","label":"buffered audio","duration":"40 ms"}],\
            "variants":[\
            {"name":"With the transcriber","participants":["Microphone","Transcriber"],\
            "messages":[{"from":"Microphone","to":"Transcriber","label":"buffered audio","duration":"40 ms"}]},\
            {"name":"Transcriber switched off","participants":["Microphone","Planner"],\
            "messages":[{"from":"Microphone","to":"Planner","label":"nothing at all"}]}]}]}}
            """
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        #expect(units.count == 2)

        let structure = units[0]
        #expect(structure.variants.map(\.name) == ["Claude route", "Custom endpoint"])
        #expect(structure.variants[0].nodes.map(\.id) == ["voice", "author"])
        #expect(structure.variants[0].edges == [.init(from: "voice", to: "author", carries: "the report")])
        #expect(structure.variants[1].nodes.map(\.id) == ["voice", "author", "endpoint"])
        #expect(structure.variants[1].nodes[2].detail == "the route the user picked")
        #expect(structure.variants[1].edges.map(\.to) == ["endpoint", "author"])
        // A state fills the arrays its kind uses and leaves the rest alone.
        #expect(structure.variants[1].participants.isEmpty)
        #expect(structure.variants[1].messages.isEmpty)
        #expect(structure.variants[1].frames.isEmpty)

        let sequence = units[1]
        #expect(sequence.variants.map(\.name) == ["With the transcriber", "Transcriber switched off"])
        #expect(sequence.variants[0].participants == ["Microphone", "Transcriber"])
        #expect(sequence.variants[0].messages == [
            .init(from: "Microphone", to: "Transcriber", label: "buffered audio", duration: "40 ms")])
        #expect(sequence.variants[1].participants == ["Microphone", "Planner"])
        #expect(sequence.variants[1].messages[0].label == "nothing at all")
        #expect(sequence.variants[1].messages[0].duration == "", "a leg nobody timed is empty, not absent")
        #expect(sequence.variants[1].nodes.isEmpty)
    }

    /// A `loop`'s states are frames: the same figure played twice, once with the part and once without, is
    /// the clearest thing a removal can show.
    @Test("a loop unit decodes a set of frames per variant")
    func parsesLoopVariants() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"loop","title":"One request, hop by hop","shape":"removal",\
            "figure":"Where the 340 ms goes",\
            "frames":[{"caption":"The cache answers.","lit_nodes":["cache"],"readout":"t = 12 ms"},\
            {"caption":"And the request is done.","lit_nodes":["browser"],"readout":"t = 20 ms"}],\
            "variants":[\
            {"name":"With the cache","frames":[\
            {"caption":"The cache answers.","lit_nodes":["cache"],"readout":"t = 12 ms"},\
            {"caption":"And the request is done.","lit_nodes":["browser"],"readout":"t = 20 ms"}]},\
            {"name":"Cache switched off","frames":[\
            {"caption":"The cache misses.","lit_nodes":["cache"],"lit_edges":["cache>db"],"readout":"t = 12 ms"},\
            {"caption":"The database answers.","lit_nodes":["db"],"readout":"t = 340 ms"}]}]}]}}
            """
        let unit = try #require(try LookupRunner.parse(Data(json.utf8)).get().units.first)
        #expect(unit.variants.map(\.name) == ["With the cache", "Cache switched off"])
        #expect(unit.variants[0].frames.count == 2)
        #expect(unit.variants[0].frames[0] == LookupUnit.Frame(
            caption: "The cache answers.", litNodes: ["cache"], litEdges: [], readout: "t = 12 ms"))
        #expect(unit.variants[1].frames[0].litEdges == ["cache>db"])
        #expect(unit.variants[1].frames[1] == LookupUnit.Frame(
            caption: "The database answers.", litNodes: ["db"], litEdges: [], readout: "t = 340 ms"))
        #expect(unit.variants[1].nodes.isEmpty)
        // The unit's own frames are the first state and are untouched by it.
        #expect(unit.frames.count == 2)
    }

    /// Most figures have one state, and every unit written before this ticket has one.
    @Test("a unit that sends no variants decodes an empty list")
    func unitWithoutVariantsDecodesEmpty() throws {
        let unit = try #require(try LookupRunner.parse(Data(Self.unitsPayload.utf8)).get().units.first)
        #expect(unit.variants.isEmpty)
    }

    @Test("the schema declares variants, with name required and the unit's own arrays inside")
    func schemaDeclaresVariants() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let units = try #require(properties["units"] as? [String: Any])
        let item = try #require(units["items"] as? [String: Any])
        let children = try #require(item["properties"] as? [String: Any])
        let variants = try #require(children["variants"] as? [String: Any])
        #expect(variants["type"] as? String == "array")

        let state = try #require(variants["items"] as? [String: Any])
        #expect(state["additionalProperties"] as? Bool == false)
        #expect(state["required"] as? [String] == ["name"], "a state the reader cannot name is one they cannot ask for")
        let stateChildren = try #require(state["properties"] as? [String: Any])
        for key in ["name", "nodes", "edges", "participants", "messages", "frames"] {
            #expect(stateChildren[key] != nil, "the schema must declare a variant's \(key)")
        }
        #expect(item["required"] as? [String] == ["kind", "title"], "variants are never required")
    }

    /// The researcher is told when a variant beats a second unit, how many, and that the ids are shared.
    @Test("the prompt says when to send variants, how many, and that the ids are the same across states")
    func promptExplainsVariants() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("`variants`"))
        #expect(rules.contains("two to four"))
        #expect(rules.contains("same ids"))
        #expect(rules.contains("`alternatives`"))
        #expect(rules.contains("`removal`"))
    }

    // MARK: -: world, a small simulation the reader turns a knob on

    /// A `world` is the researcher writing the real relation out as a pure function, with the knobs and the
    /// readouts named.
    @Test("a world unit decodes its inputs, its readouts, its function and its own figure")
    func parsesAWorld() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","units":[\
            {"kind":"world","title":"First sample, and what sets it",\
            "shape":"parameter","why_shown":"the reader can set the runway and see the wait move",\
            "inputs":[{"id":"runway","label":"Runway frames","min":1,"max":24,"step":1,"value":6,"unit":"frames"},\
            {"id":"speed","label":"Generation speed","min":0.5,"max":8,"step":0.5,"value":3,"unit":"x real time"}],\
            "readouts":[{"id":"wait","label":"First sample","unit":"ms"}],\
            "function":"var audio = i.runway * 80;\\nreturn { wait: Math.round(audio / i.speed) };",\
            "nodes":[{"id":"model","label":"PocketTTS","detail":"{wait} ms"}],\
            "edges":[{"from":"model","to":"speaker","carries":"the first sample"}],\
            "leaves_out":"the model load, which happens once at launch",\
            "evidence":["Sources/CanvasCore/Voice/PocketTTS.swift:212"]}]}}
            """
        let unit = try #require(try LookupRunner.parse(Data(json.utf8)).get().units.first)
        #expect(unit.kind == .world)
        #expect(unit.shape == .parameter)
        #expect(unit.inputs == [
            .init(id: "runway", label: "Runway frames", min: 1, max: 24, step: 1, value: 6, unit: "frames"),
            .init(id: "speed", label: "Generation speed", min: 0.5, max: 8, step: 0.5, value: 3, unit: "x real time")
        ])
        #expect(unit.readouts == [.init(id: "wait", label: "First sample", unit: "ms")])
        #expect(unit.function == "var audio = i.runway * 80;\nreturn { wait: Math.round(audio / i.speed) };")
        #expect(unit.nodes.first?.detail == "{wait} ms")
        #expect(unit.edges.first?.carries == "the first sample")
        #expect(unit.leavesOut == "the model load, which happens once at launch")
        #expect(unit.basis == nil, "worlds written before the Phase 2 basis are still readable")
    }

    @Test("a sourced scenario keeps its evidence, plain-language summary, and declared chart")
    func parsesAGroundedScenarioAcrossDomains() throws {
        let json = #"""
            {"structured_output":{"spoken":"s","detail":"d","units":[\#
            {"kind":"world","title":"Packing capacity","basis":"sourced",\#
            "evidence":["warehouse-notes.md:12-18"],\#
            "summary":"More packing stations raise hourly capacity while average handling time stays fixed in this simplified calculation.",\#
            "inputs":[{"id":"stations","label":"Packing stations","min":1,"max":12,"step":1,"value":4}],\#
            "readouts":[{"id":"orders","label":"Orders per hour"}],\#
            "function":"return { orders: i.stations * 18 };",\#
            "chart":{"input_id":"stations","readout_ids":["orders"]}}]}}
            """#
        let unit = try #require(try LookupRunner.parse(Data(json.utf8)).get().units.first)
        #expect(unit.basis == .sourced)
        #expect(unit.evidence == ["warehouse-notes.md:12-18"])
        #expect(unit.summary.contains("packing stations"))
        #expect(unit.chart == .init(inputID: "stations", readoutIDs: ["orders"]))
    }

    @Test("a new scenario must state a recognised basis, summary, provenance, and valid chart")
    func rejectsPartialOrUngroundedScenarios() throws {
        let base = #""inputs":[{"id":"x","label":"X","min":0,"max":10,"step":1,"value":4}],"readouts":[{"id":"y","label":"Y"}],"function":"return { y: i.x };""#
        let bodies = [
            #"{"kind":"world","title":"Missing basis",\#(base),"summary":"A summary."}"#,
            #"{"kind":"world","title":"Bad basis","basis":"guessed",\#(base),"summary":"A summary."}"#,
            #"{"kind":"world","title":"No sourced evidence","basis":"sourced",\#(base),"summary":"A summary."}"#,
            #"{"kind":"world","title":"No illustrative assumptions","basis":"illustrative",\#(base),"summary":"A summary."}"#,
            #"{"kind":"world","title":"Bad chart","basis":"observed","evidence":["notes:1"],\#(base),"summary":"A summary.","chart":{"input_id":"missing","readout_ids":["y"]}}"#,
            #"{"kind":"world","title":"Partial chart","basis":"observed","evidence":["notes:1"],\#(base),"summary":"A summary.","chart":{"input_id":"x"}}"#
        ]
        for body in bodies {
            let json = #"{"structured_output":{"spoken":"s","detail":"d","units":[\#(body)]}}"#
            #expect(try LookupRunner.parse(Data(json.utf8)).get().units.isEmpty, "\(body)")
        }
    }

    /// The five ways a world is not a world.
    @Test("a world with no inputs, no readouts, no function, a backwards range or a value outside it is dropped")
    func dropsAnUnrunnableWorld() throws {
        let bodies = [
            #"{"kind":"world","title":"No inputs","readouts":[{"id":"r","label":"R"}],"function":"return { r: 1 };"}"#,
            #"{"kind":"world","title":"No readouts","inputs":[{"id":"a","label":"A","min":0,"max":2,"step":1,"value":1}],"function":"return {};"}"#,
            #"{"kind":"world","title":"No function","inputs":[{"id":"a","label":"A","min":0,"max":2,"step":1,"value":1}],"readouts":[{"id":"r","label":"R"}]}"#,
            #"{"kind":"world","title":"Backwards range","inputs":[{"id":"a","label":"A","min":9,"max":2,"step":1,"value":3}],"readouts":[{"id":"r","label":"R"}],"function":"return { r: i.a };"}"#,
            #"{"kind":"world","title":"Starts outside","inputs":[{"id":"a","label":"A","min":0,"max":2,"step":1,"value":7}],"readouts":[{"id":"r","label":"R"}],"function":"return { r: i.a };"}"#
        ]
        for body in bodies {
            let json = #"{"structured_output":{"spoken":"s","detail":"d","units":[\#(body)]}}"#
            #expect(try LookupRunner.parse(Data(json.utf8)).get().units.isEmpty, "\(body)")
        }
    }

    /// The readout the function never returns is the quiet one: the sliders move, the number never does, and
    /// nothing on screen says why.
    @Test("a world whose function never mentions a readout id is dropped")
    func dropsAWorldWithAnUnreachableReadout() throws {
        let json = #"""
            {"structured_output":{"spoken":"s","detail":"d","units":[\#
            {"kind":"world","title":"Readout nobody returns",\#
            "inputs":[{"id":"a","label":"A","min":0,"max":2,"step":1,"value":1}],\#
            "readouts":[{"id":"seen","label":"Seen"},{"id":"unseen","label":"Unseen"}],\#
            "function":"return { seen: i.a };"}]}}
            """#
        #expect(try LookupRunner.parse(Data(json.utf8)).get().units.isEmpty)
    }

    /// A world that runs is kept whole, including the kinds beside it: one unit dropped is never the report dropped.
    @Test("a good world stands beside the other units")
    func keepsAGoodWorldBesideOtherUnits() throws {
        let json = #"""
            {"structured_output":{"spoken":"s","detail":"d","units":[\#
            {"kind":"claim","title":"The wait is the runway"},\#
            {"kind":"world","title":"First sample","shape":"parameter",\#
            "inputs":[{"id":"runway","label":"Runway frames","min":1,"max":24,"step":1,"value":6,"unit":"frames"}],\#
            "readouts":[{"id":"wait","label":"First sample","unit":"ms"}],\#
            "function":"return { wait: i.runway * 80 };"}]}}
            """#
        let units = try LookupRunner.parse(Data(json.utf8)).get().units
        #expect(units.map(\.title) == ["The wait is the runway", "First sample"])
        #expect(units[1].function == "return { wait: i.runway * 80 };")
    }

    /// The schema is where the researcher learns the three keys and the shape of each one.
    @Test("the schema declares world with its inputs, relationship basis, and optional chart")
    func schemaDeclaresWorld() throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let units = try #require(properties["units"] as? [String: Any])
        let item = try #require(units["items"] as? [String: Any])
        let children = try #require(item["properties"] as? [String: Any])

        let kind = try #require(children["kind"] as? [String: Any])
        #expect((kind["enum"] as? [String])?.contains("world") == true)

        let inputs = try #require(children["inputs"] as? [String: Any])
        let input = try #require((inputs["items"] as? [String: Any])?["properties"] as? [String: Any])
        for key in ["id", "label", "min", "max", "step", "value", "unit"] {
            #expect(input[key] != nil, "the schema must declare inputs.\(key)")
        }
        let readouts = try #require(children["readouts"] as? [String: Any])
        let readout = try #require((readouts["items"] as? [String: Any])?["properties"] as? [String: Any])
        for key in ["id", "label", "unit"] {
            #expect(readout[key] != nil, "the schema must declare readouts.\(key)")
        }
        let function = try #require(children["function"] as? [String: Any])
        #expect(function["type"] as? String == "string")
        let description = try #require(function["description"] as? String)
        #expect(description.contains("pure"))
        #expect(description.contains("keyed by readout id"))
        let basis = try #require(children["basis"] as? [String: Any])
        #expect(basis["enum"] as? [String] == ["observed", "sourced", "illustrative"])
        #expect(children["assumptions"] != nil)
        #expect(children["summary"] != nil)
        let chart = try #require(children["chart"] as? [String: Any])
        let chartFields = try #require(chart["properties"] as? [String: Any])
        #expect(chartFields["input_id"] != nil)
        #expect(chartFields["readout_ids"] != nil)

        let media = try #require(properties["media"] as? [String: Any])
        #expect(media["type"] as? String == "object")
    }

    /// The three sentences that keep a world from becoming a toy: when to send one, that the function comes
    /// out of the code, and that the constants are read and never guessed.
    @Test("the prompt says when to send a grounded world without tying it to a code topic")
    func promptExplainsWorld() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("`world`"))
        #expect(rules.contains("what if"))
        #expect(rules.contains("at most one"))
        #expect(rules.contains("observed") && rules.contains("sourced") && rules.contains("illustrative"))
        #expect(rules.contains("plain-text `summary`"))
        #expect(rules.contains("never silently upgrade an illustration into evidence"))
    }
    // MARK: -: one report for every background run

    /// A read-only run's debrief: an account of a look-up that changed nothing.
    private static let readOnlyDebriefPayload = """
        {"type":"result","structured_output":{"spoken":"Four callers.","detail":"d",\
        "units":[{"kind":"claim","title":"Four callers","body":"All four are in CanvasCore."}],\
        "debrief":{\
        "background":"Nobody had counted the callers.",\
        "goal":"Say where the helper is called from.",\
        "decisions":[{"decision":"Counted callers with the code graph rather than grep.",\
        "alternatives":[{"alternative":"grep over the whole tree",\
        "whyNot":"it matches comments and strings as well as calls"}]}],\
        "didDo":[],\
        "openQuestions":["whether the test targets call it too"],\
        "verified":["read CanvasCore/Helper.swift"],\
        "notVerified":["the app target"]}}}
        """

    @Test("a read-only run's debrief decodes with no changes, and carries the account of the run")
    func parsesReadOnlyDebrief() throws {
        let answer = try LookupRunner.parse(Data(Self.readOnlyDebriefPayload.utf8)).get()
        let debrief = try #require(answer.debrief)
        #expect(debrief.changes.isEmpty, "a look-up that changed nothing has no changes")
        #expect(debrief.didDo.isEmpty)
        #expect(debrief.decisions.count == 1)
        #expect(debrief.decisions.first?.decision == "Counted callers with the code graph rather than grep.")
        #expect(debrief.decisions.first?.alternatives.map(\.alternative) == ["grep over the whole tree"])
        #expect(debrief.decisions.first?.alternatives.first?.whyNot
                    == "it matches comments and strings as well as calls")
        #expect(debrief.openQuestions == ["whether the test targets call it too"])
        #expect(answer.units.count == 1, "the report for the screen is filled on a run with a debrief too")
    }

    /// The account of an implementation run: what was done, in order, and the decisions taken along the way,
    /// beside the changes.
    @Test("an implementation run's debrief carries didDo in order beside its changes")
    func parsesImplementationDebrief() throws {
        let json = """
            {"structured_output":{"spoken":"s","detail":"d","debrief":{"background":"b","goal":"g",\
            "changes":[{"file":"f.swift","why":"w","hunk":"@@ -1 +1 @@"}],\
            "didDo":["wrote the failing test","moved the helper","ran HelperTests"],\
            "decisions":[{"decision":"Kept the old name","alternatives":[]}],\
            "openQuestions":[]}}}
            """
        let debrief = try #require(try LookupRunner.parse(Data(json.utf8)).get().debrief)
        #expect(debrief.didDo == ["wrote the failing test", "moved the helper", "ran HelperTests"])
        #expect(debrief.changes.count == 1)
        #expect(debrief.decisions.first?.alternatives.isEmpty == true)
        #expect(debrief.openQuestions.isEmpty)
    }

    /// Neither is a failure; the new arrays are empty.
    @Test("a debrief with none of the new arrays parses with them empty")
    func debriefWithoutTheRunAccountParses() throws {
        let debrief = try #require(try LookupRunner.parse(Data(Self.debriefPayload.utf8)).get().debrief)
        #expect(debrief.decisions.isEmpty)
        #expect(debrief.didDo.isEmpty)
        #expect(debrief.openQuestions.isEmpty)
        #expect(debrief.changes.count == 2, "the rest of the old debrief is unaffected")
    }

    @Test("the schema requires only background and goal, and declares the run account")
    func schemaDeclaresTheRunAccount() throws {
        let parsed = try JSONSerialization
            .jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let debrief = try #require(properties["debrief"] as? [String: Any])
        #expect(debrief["required"] as? [String] == ["background", "goal"],
                "a read-only run has no changes and is still a whole report")
        let children = try #require(debrief["properties"] as? [String: Any])
        for key in ["decisions", "didDo", "openQuestions"] {
            #expect(children[key] != nil, "the schema must declare \(key)")
        }
        let decision = try #require((children["decisions"] as? [String: Any])?["items"] as? [String: Any])
        #expect(decision["additionalProperties"] as? Bool == false)
        #expect(decision["required"] as? [String] == ["decision"])
        let alternatives = try #require((decision["properties"] as? [String: Any])?["alternatives"]
                                            as? [String: Any])
        let alternative = try #require(alternatives["items"] as? [String: Any])
        #expect(alternative["required"] as? [String] == ["alternative", "whyNot"])
        let debriefDescription = try #require(debrief["description"] as? String)
        #expect(debriefDescription.contains("every run"),
                "the debrief is the account of the run, not a section for changes only")
        let units = try #require(properties["units"] as? [String: Any])
        let unitsDescription = try #require(units["description"] as? String)
        #expect(unitsDescription.contains("every run"),
                "the report for the screen is filled on a change too")
    }

    /// What the Debug panel prints when the report is handed to the author.
    @Test("a debrief names the sections it filled, with the count of each list")
    func sectionsPresentNamesWhatWasFilled() {
        let debrief = LookupDebrief(
            background: "b", goal: "g",
            changes: [.init(file: "f.swift", why: "w", hunk: "@@ -1 +1 @@")],
            verified: ["ran the suite"],
            didDo: ["moved the helper"],
            decisions: [.init(decision: "kept the name")],
            openQuestions: ["whether the retry path needs it"]
        )
        #expect(debrief.sectionsPresent
                    == ["background", "goal", "changes 1", "verified 1", "didDo 1",
                        "decisions 1", "openQuestions 1"])
    }

    @Test("a debrief with nothing but its prose names only background and goal")
    func sectionsPresentOfAReadOnlyRun() {
        #expect(LookupDebrief(background: "b", goal: "g").sectionsPresent
                    == ["background", "goal"])
    }

    /// The paragraph the researcher reads.
    @Test("the prompt asks for the debrief on every run, and for units on every run")
    func promptAsksForOneReportEveryRun() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("every run"))
        #expect(rules.contains("`didDo`"))
        #expect(rules.contains("`decisions`"))
        #expect(rules.contains("`openQuestions`"))
        #expect(rules.contains("read and changed nothing"),
                "the sections a run that changed nothing leaves empty are named")
        #expect(rules.contains("causal order"), "a change still fills changes in causal order")
    }

    // MARK: - And: explanation mode, and the questions that follow

    /// The report an explanation comes back as.
    private static let explanationPayload = """
        {"type":"result","structured_output":{"spoken":"s","detail":"d",\
        "mode":"explanation",\
        "promise":"  After this you can say which answers the gate lets through.  ",\
        "usual_answer":"The short answer is that it uses a threshold, which does not say what the threshold is measured on.",\
        "follow_ups":["  What sets the threshold?  ","How often does the gate fire?","","What happens when it refuses?"],\
        "units":[{"kind":"claim","title":"One real turn","body":"b",\
        "prose":"  Think of the gate as a bouncer with a clipboard.  ",\
        "try_this":"Drag the threshold and watch which answers Canvas acts on.",\
        "hand_off":"You still cannot say where the number comes from; the next unit answers that."}]}}
        """

    @Test("an explanation report decodes its mode, promise, usual answer and follow-ups, trimmed")
    func parsesExplanationFields() throws {
        let answer = try LookupRunner.parse(Data(Self.explanationPayload.utf8)).get()
        #expect(answer.mode == .explanation)
        #expect(answer.mode.rawValue == "explanation")
        #expect(answer.promise == "After this you can say which answers the gate lets through.")
        #expect(answer.usualAnswer.hasPrefix("The short answer is that it uses a threshold"))
        #expect(answer.followUps == ["What sets the threshold?",
                                     "How often does the gate fire?",
                                     "What happens when it refuses?"],
                "blank entries are dropped and the rest are trimmed")
    }

    @Test("a unit carries its prose, its directive and its hand-off, trimmed")
    func parsesUnitTeachingFields() throws {
        let answer = try LookupRunner.parse(Data(Self.explanationPayload.utf8)).get()
        let unit = try #require(answer.units.first)
        #expect(unit.prose == "Think of the gate as a bouncer with a clipboard.")
        #expect(unit.tryThis == "Drag the threshold and watch which answers Canvas acts on.")
        #expect(unit.handOff.hasPrefix("You still cannot say where the number comes from"))
    }

    @Test("a report with none of the new fields is an answer, with nothing added")
    func parsesReportWithoutTheNewFields() throws {
        let answer = try LookupRunner.parse(Data(envelope.utf8)).get()
        #expect(answer.mode == .answer)
        #expect(answer.mode.rawValue == "answer")
        #expect(answer.promise.isEmpty)
        #expect(answer.usualAnswer.isEmpty)
        #expect(answer.followUps.isEmpty)
    }

    @Test("wrong types and an unknown mode fall back rather than losing the answer")
    func toleratesWrongTypesInTheNewFields() throws {
        let json = #"{"structured_output":{"spoken":"s","detail":"d","mode":"lesson","promise":7,"usual_answer":["a"],"follow_ups":"What next?","units":[{"kind":"claim","title":"t","prose":12,"try_this":[],"hand_off":null}]}}"#
        let answer = try LookupRunner.parse(Data(json.utf8)).get()
        #expect(answer.mode == .answer, "a mode outside the two is the default, not a failure")
        #expect(answer.promise.isEmpty)
        #expect(answer.usualAnswer.isEmpty)
        #expect(answer.followUps.isEmpty)
        let unit = try #require(answer.units.first)
        #expect(unit.prose.isEmpty)
        #expect(unit.tryThis.isEmpty)
        #expect(unit.handOff.isEmpty)
    }

    @Test("follow-ups are capped at four")
    func capsFollowUpsAtFour() throws {
        let json = #"{"structured_output":{"spoken":"s","detail":"d","follow_ups":["one","two","three","four","five","six"]}}"#
        let answer = try LookupRunner.parse(Data(json.utf8)).get()
        #expect(answer.followUps == ["one", "two", "three", "four"])
    }

    @Test("the old initialisers still build an answer and a unit unchanged")
    func theNewFieldsAreDefaulted() {
        let answer = LookupAnswer(spoken: "s", detail: "d")
        #expect(answer.mode == .answer)
        #expect(answer.followUps.isEmpty)
        let unit = LookupUnit(kind: .claim, title: "t")
        #expect(unit.prose.isEmpty)
        #expect(unit.tryThis.isEmpty)
        #expect(unit.handOff.isEmpty)
    }

    @Test("the schema declares the explanation fields without requiring any of them")
    func schemaDeclaresTheExplanationFields() throws {
        let parsed = try JSONSerialization
            .jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let mode = try #require(properties["mode"] as? [String: Any])
        #expect(mode["enum"] as? [String] == ["answer", "explanation"])
        for key in ["promise", "usual_answer", "follow_ups"] {
            #expect(properties[key] != nil, "the schema must declare \(key)")
        }
        let followUps = try #require(properties["follow_ups"] as? [String: Any])
        #expect(followUps["type"] as? String == "array")
        #expect(parsed?["required"] as? [String] == ["spoken", "detail"],
                "the new fields are optional, like every field but the two")

        let units = try #require(properties["units"] as? [String: Any])
        let item = try #require(units["items"] as? [String: Any])
        #expect(item["additionalProperties"] as? Bool == false,
                "the unit item still rejects a renamed field")
        let unitFields = try #require(item["properties"] as? [String: Any])
        for key in ["prose", "try_this", "hand_off"] {
            #expect(unitFields[key] != nil, "the schema must declare \(key) on a unit")
        }
        let prose = try #require(unitFields["prose"] as? [String: Any])
        #expect((prose["description"] as? String)?.contains("120 words") == true)
    }

    /// The paragraph that makes a lesson possible.
    @Test("the prompt says when to choose explanation mode and what a lesson carries")
    func promptDescribesExplanationMode() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("EXPLANATION MODE"))
        #expect(rules.contains("five to eight units"))
        #expect(rules.contains("the FIRST unit is a concrete instance"))
        #expect(rules.contains("`promise`") && rules.contains("`usual_answer`"))
        #expect(rules.contains("`try_this`") && rules.contains("`hand_off`"))
        #expect(rules.contains("120 words"))
        #expect(rules.contains("physical or everyday referent"))
        #expect(rules.contains("Up to three `predict`"))
        #expect(rules.contains("after the units that teach its rows"))
    }

    @Test("the claim-alone rule is scoped to answer mode")
    func promptScopesTheClaimAloneRule() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("In answer mode, when they asked for an answer, the claim alone "
                               + "may be the whole report"))
    }

    @Test("the prompt lets a figure of an outside subject rest on its sources")
    func promptCoversNonCodeSubjects() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("NON-CODE SUBJECTS"))
        #expect(rules.contains("outside this repository"))
        #expect(rules.contains("Never draw a mechanism no source describes"))
    }

    @Test("the prompt asks for three independent sources and says when to caveat one account")
    func promptAsksForSources() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("SOURCES"))
        #expect(rules.contains("at least three independent sources"))
        #expect(rules.contains("not only the page the person pasted"))
        #expect(rules.contains("only the vendor's own account exists"))
    }

    @Test("the prompt asks for two to four follow-up questions in every mode")
    func promptAsksForFollowUps() {
        let rules = LookupRunner.structuredFieldsRules
        #expect(rules.contains("FOLLOW-UPS"))
        #expect(rules.contains("two to four"))
        #expect(rules.contains("answerable by another run"))
        #expect(rules.contains("Leave it empty rather than padding"))
    }

    /// It now says which unit a video suits and which three it never does.
    @Test("the media description says what video suits and where it never goes")
    func schemaDescribesWhenVideoSuits() throws {
        let parsed = try JSONSerialization
            .jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any]
        let properties = try #require(parsed?["properties"] as? [String: Any])
        let media = try #require(properties["media"] as? [String: Any])
        let description = try #require(media["description"] as? String)
        #expect(description.contains("causal or temporal story the reader cannot drive"))
        #expect(description.contains("never a `world`, a unit with `predict`, or a `table`"))
        #expect(!description.contains("adds meaning beyond the text"),
                "the sentence that argued against choosing video at all is gone")
    }
}

}
