import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work
@testable import TestSupport

// The wire between Canvas and `claude -p --input-format stream-json
// --permission-prompt-tool stdio`, as OBSERVED on this machine (claude
// 2.1.247, 2026-08-30) rather than as documented — `--permission-prompt-tool`
// does not appear in `--help` at all.
//
// Every fixture below is a line that was actually seen on the wire, copied
// verbatim. That is the point of this suite: the protocol is undocumented, so
// the only thing keeping the encoder honest is a transcript of a real
// exchange. A "tidied up" fixture would pin nothing.

@Suite
struct AgentProtocolTests {

    // MARK: - What Canvas sends

    @Test("the handshake is one line, and it is the line the CLI answered")
    func initializeRequest() throws {
        let line = AgentProtocol.initializeRequest(id: "init-1")
        #expect(!line.contains("\n"), "one JSON object per line — a newline mid-object ends it early")

        let object = try #require(json(line))
        #expect(object["type"] as? String == "control_request")
        #expect(object["request_id"] as? String == "init-1")
        let request = try #require(object["request"] as? [String: Any])
        #expect(request["subtype"] as? String == "initialize")
        #expect(request["hooks"] as? [String: Any] != nil,
                "the CLI expects the key even when Canvas installs no hooks")
    }

    /// Under `--input-format stream-json` the prompt is no longer raw stdin
    /// text: it is this message. A runner that kept writing the brief as
    /// plain bytes would have the CLI sit waiting for a JSON object forever.
    @Test("the brief travels as a user message, not as raw stdin text")
    func userMessage() throws {
        let line = AgentProtocol.userMessage("add a rate limiter\n\nwith a trailer")
        #expect(!line.contains("\n"), "the newlines in the brief must be escaped, not emitted")

        let object = try #require(json(line))
        #expect(object["type"] as? String == "user")
        let message = try #require(object["message"] as? [String: Any])
        #expect(message["role"] as? String == "user")
        #expect(message["content"] as? String == "add a rate limiter\n\nwith a trailer",
                "the brief round-trips exactly, newlines included")
    }

    // MARK: - What the CLI sends

    /// The observed request, verbatim.
    private static let canUseToolLine = #"""
        {"type":"control_request","request_id":"req-7","request":{"subtype":"can_use_tool","tool_name":"Write","display_name":"Write","input":{"file_path":"/tmp/probe3.txt","content":"hi"},"description":"probe3.txt","permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}],"tool_use_id":"toolu_01ABC"}}
        """#

    @Test("a can_use_tool request decodes into every field the answer needs")
    func decodesPermissionRequest() throws {
        guard case let .permissionRequest(request) = AgentProtocol.decode(line: Self.canUseToolLine) else {
            Issue.record("expected a permission request, got \(AgentProtocol.decode(line: Self.canUseToolLine))")
            return
        }
        #expect(request.requestID == "req-7")
        #expect(request.toolName == "Write")
        #expect(request.displayName == "Write")
        #expect(request.description == "probe3.txt")
        #expect(request.toolUseID == "toolu_01ABC")
        #expect(request.string("file_path") == "/tmp/probe3.txt")
        #expect(request.string("content") == "hi")

        let suggestion = try #require(request.suggestions.first)
        #expect(suggestion.type == "setMode")
        #expect(suggestion.mode == "acceptEdits")
        #expect(suggestion.destination == "session")
    }

    @Test("the CLI's answer to the handshake is not mistaken for anything")
    func controlResponseIsNotARequest() {
        let line = #"{"type":"control_response","response":{"subtype":"success","request_id":"init-1","response":{"commands":[]}}}"#
        guard case .other = AgentProtocol.decode(line: line) else {
            Issue.record("the initialize acknowledgement decoded as \(AgentProtocol.decode(line: line))")
            return
        }
    }

    /// The final envelope is unchanged by the interactive protocol — the
    /// lookup lane still reads `structured_output` out of it — so `decode`
    /// hands the line back whole rather than picking it apart a second time.
    @Test("the result envelope comes back as bytes the existing parser can read")
    func decodesResult() throws {
        let line = #"{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.4,"structured_output":{"spoken":"It builds.","detail":"It builds, via SwiftPM."}}"#
        guard case let .result(data) = AgentProtocol.decode(line: line) else {
            Issue.record("expected a result, got \(AgentProtocol.decode(line: line))")
            return
        }
        guard case let .success(answer) = LookupRunner.parse(data) else {
            Issue.record("the existing envelope parser could not read it back")
            return
        }
        #expect(answer.spoken == "It builds.")
    }

    @Test("an assistant tool call is activity, in the same words the pane already uses")
    func decodesActivity() {
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/repo/README.md"}}]}}"#
        guard case let .activity(sentence) = AgentProtocol.decode(line: line) else {
            Issue.record("expected activity, got \(AgentProtocol.decode(line: line))")
            return
        }
        #expect(sentence == "Reading README.md")
    }

    @Test("bookkeeping and non-JSON diagnostics are neither activity nor an event")
    func decodesNoise() {
        for line in [
            #"{"type":"system","subtype":"init","tools":[]}"#,
            "Client.listTools() called but server does not advertise tools capability",
            "",
        ] {
            guard case .other = AgentProtocol.decode(line: line) else {
                Issue.record("\(line) decoded as \(AgentProtocol.decode(line: line))")
                continue
            }
        }
    }

    // MARK: - What Canvas answers

    private func request() throws -> PermissionRequest {
        guard case let .permissionRequest(request) = AgentProtocol.decode(line: Self.canUseToolLine) else {
            throw DecodeFailure()
        }
        return request
    }

    private struct DecodeFailure: Error {}

    /// `updatedInput` is not optional and it is not a summary: the CLI runs
    /// the tool with whatever this field says, so an allow that dropped a key
    /// would silently run a DIFFERENT call from the one the person approved.
    @Test("allow echoes the tool's own input back, unchanged")
    func allowResponse() throws {
        let line = AgentProtocol.permissionResponse(to: try request(), decision: .allow)
        #expect(!line.contains("\n"))

        let inner = try #require(responseBody(line))
        #expect(inner["behavior"] as? String == "allow")
        let updated = try #require(inner["updatedInput"] as? [String: Any])
        #expect(updated["file_path"] as? String == "/tmp/probe3.txt")
        #expect(updated["content"] as? String == "hi")
        #expect(inner["updatedPermissions"] == nil, "no suggestion was accepted")
    }

    @Test("the envelope names the request it answers, and reports the control call itself as success")
    func responseEnvelope() throws {
        let line = AgentProtocol.permissionResponse(to: try request(), decision: .deny(reason: "no"))
        let object = try #require(json(line))
        #expect(object["type"] as? String == "control_response")
        let response = try #require(object["response"] as? [String: Any])
        // `success` describes the control request, never the decision: a deny
        // is a successfully delivered answer, not a failed one.
        #expect(response["subtype"] as? String == "success")
        #expect(response["request_id"] as? String == "req-7")
    }

    @Test("deny carries the reason, so the transcript says why rather than just no")
    func denyResponse() throws {
        let line = AgentProtocol.permissionResponse(
            to: try request(), decision: .deny(reason: "nobody answered within two minutes"))
        let inner = try #require(responseBody(line))
        #expect(inner["behavior"] as? String == "deny")
        #expect(inner["message"] as? String == "nobody answered within two minutes")
        #expect(inner["updatedInput"] == nil)
    }

    /// "Allow all edits this session" is not a second allow — it is an allow
    /// plus the CLI's own suggestion handed back, which is what stops it
    /// asking again for the rest of the run.
    @Test("allowing with a suggestion sends the suggestion back verbatim, alongside the allow")
    func allowWithSuggestionResponse() throws {
        let request = try request()
        let suggestion = try #require(request.suggestions.first)
        let line = AgentProtocol.permissionResponse(to: request, decision: .allowWithSuggestion(suggestion))

        let inner = try #require(responseBody(line))
        #expect(inner["behavior"] as? String == "allow")
        #expect(inner["updatedInput"] as? [String: Any] != nil, "still the input, unchanged")
        let permissions = try #require(inner["updatedPermissions"] as? [[String: Any]])
        #expect(permissions.count == 1)
        #expect(permissions[0]["type"] as? String == "setMode")
        #expect(permissions[0]["mode"] as? String == "acceptEdits")
        #expect(permissions[0]["destination"] as? String == "session")
    }

    // MARK: - End of turn (VOI-93)

    /// The lines are the tail of a real run — `/tmp/probe3-raw.jsonl`, session
    /// `6d23fa7b…`, 2026-09-07 — copied into
    /// `Tests/Fixtures/agent-stream/structured-output-end-of-turn.jsonl` rather
    /// than typed here, because the `StructuredOutput` call carries the whole
    /// answer and is six kilobytes wide. Same rule as the rest of this suite:
    /// the protocol is undocumented, so a tidied fixture would pin nothing.
    private func endOfTurnFixture() throws -> [String] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agent-stream/structured-output-end-of-turn.jsonl")
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    /// The turn ends at the `StructuredOutput` tool RESULT, and not one line
    /// earlier. Under `--json-schema` that is the last thing the agent does,
    /// which is what makes closing stdin there safe: no tool is left to ask
    /// permission for.
    @Test("the turn ends on the StructuredOutput tool result, never before it")
    func endOfTurnIsTheStructuredOutputResult() throws {
        let lines = try endOfTurnFixture()
        let watch = TurnWatch()
        // Kept per LINE, not per event, because WHICH line ends the turn is
        // the whole claim — a count alone would pass for a watch that fired on
        // the assistant's long text answer three lines earlier.
        var endedOn: [String] = []
        for line in lines {
            for event in AgentStreamEvent.decode(line: line) where watch.endOfTurn(event) == "structured-output" {
                endedOn.append(line)
            }
        }
        #expect(endedOn.count == 1, "exactly one end of turn in a turn")
        #expect(endedOn.first?.contains("Structured output provided successfully") == true,
                "the CLI's own answer to the structured-output call is the line that ends it")
    }

    /// Why the brief's other signal is not implemented. It asked for an
    /// assistant message with `stop_reason: "end_turn"`; the stream has none.
    /// And the fixture shows why leaning on the last assistant TEXT message
    /// instead would have been worse than the bug: the CLI answers it with a
    /// synthetic "[structured-output-enforce]" user turn and the agent then
    /// makes the call that carries the answer. Closing stdin at the text would
    /// have cut the answer off.
    @Test("no assistant message carries a stop_reason, and the text is not the end of the turn")
    func assistantMessagesCarryNoStopReason() throws {
        let lines = try endOfTurnFixture()
        let assistantLines = lines.compactMap(json).filter { $0["type"] as? String == "assistant" }
        #expect(!assistantLines.isEmpty)
        for message in assistantLines.compactMap({ $0["message"] as? [String: Any] }) {
            #expect(message["stop_reason"] is NSNull || message["stop_reason"] == nil,
                    "stop_reason is null on every assistant line of the real stream")
        }
        #expect(lines.contains { $0.contains("[structured-output-enforce]") },
                "the CLI's own proof that the last text message is not the end of the turn")
    }

    /// A structured-output call the CLI REFUSED is not the end of anything —
    /// it tells the agent to try again, and the retry is what carries the
    /// answer.
    @Test("a failed StructuredOutput result does not end the turn")
    func failedStructuredOutputIsNotEndOfTurn() {
        let watch = TurnWatch()
        let call = AgentStreamEvent(kind: .toolUse(id: "toolu_1", name: "StructuredOutput", inputJSON: "{}"))
        #expect(watch.endOfTurn(call) == nil)
        let failed = AgentStreamEvent(kind: .toolResult(toolUseID: "toolu_1", text: "invalid", isError: true))
        #expect(watch.endOfTurn(failed) == nil)
        let retried = AgentStreamEvent(kind: .toolResult(toolUseID: "toolu_1", text: "Structured output provided successfully", isError: false))
        #expect(watch.endOfTurn(retried) == "structured-output")
    }

    /// Another tool answering is ordinary progress. Only the id the
    /// structured-output call was made under counts.
    @Test("an unrelated tool result never ends the turn")
    func unrelatedToolResultIsNotEndOfTurn() {
        let watch = TurnWatch()
        _ = watch.endOfTurn(AgentStreamEvent(kind: .toolUse(id: "toolu_1", name: "StructuredOutput", inputJSON: "{}")))
        #expect(watch.endOfTurn(AgentStreamEvent(kind: .toolResult(toolUseID: "toolu_other", text: "ok", isError: false))) == nil)
    }

    // MARK: - The registry (VOI-93)

    /// The correctness property the Stop-hook path rests on: an event for a
    /// session Canvas has nothing open for closes nothing and says nothing.
    @Test("closing a session with no open channel is a no-op that traces nothing")
    func closingAnUnknownSessionDoesNothing() {
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        #expect(registry.close(sessionID: "someone-elses-session", reason: "stop-hook") == false)
        #expect(traced.lines.isEmpty)
    }

    /// One close per run, whichever signal gets there first — the trace names
    /// the winner and the loser leaves no second line to read.
    @Test("a channel closes once, and the trace names the signal that closed it")
    func closesOnceAndNamesTheReason() {
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        let channel = ProcessRunner.StdinChannel()
        registry.register(channel, for: "run-1")

        #expect(registry.close(sessionID: "run-1", reason: "structured-output"))
        #expect(channel.isClosed)
        #expect(registry.close(sessionID: "run-1", reason: "stop-hook") == false)
        #expect(traced.lines == ["lookup stdin closed run=run-1 reason=structured-output"])
    }

    // MARK: - The Stop hook never closes stdin on a live run (VOI-139)

    /// 2026-09-13, run `4900b090`: the model ended its turn to wait for a
    /// background subagent, the Stop hook fired on that turn end, and Canvas
    /// closed the stdin of a child that was still working. A run that ends its
    /// own turn on the stream closes its own channel when the turn is really
    /// over; until then the hook is not evidence that anything has finished.
    @Test("a Stop event for a live child is ignored, and the trace says why")
    func stopEventIsIgnoredWhileTheChildIsAlive() {
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        let channel = ProcessRunner.StdinChannel()
        registry.register(channel, for: "run-1")
        registry.markLive("run-1")

        #expect(registry.closeOnStopEvent(sessionID: "run-1") == false)
        #expect(!channel.isClosed, "the child was still working and its stdin was closed under it")
        #expect(traced.lines == ["lookup stop event ignored run=run-1 reason=child alive"])

        // The result path is untouched: it is still what ends the conversation.
        #expect(registry.close(sessionID: "run-1", reason: "result"))
        #expect(channel.isClosed)
        #expect(traced.lines.last == "lookup stdin closed run=run-1 reason=result")
    }

    /// The lane with no end-of-turn signal of its own — a work brief carries
    /// no `--json-schema` — keeps the hook as its only close, exactly as
    /// before.
    @Test("a Stop event for a run with no live self-closing child closes it as the hook always did")
    func stopEventStillClosesARunThatIsNotMarkedLive() {
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        let channel = ProcessRunner.StdinChannel()
        registry.register(channel, for: "run-1")

        #expect(registry.closeOnStopEvent(sessionID: "run-1"))
        #expect(channel.isClosed)
        #expect(traced.lines == ["lookup stdin closed run=run-1 reason=stop-hook"])
    }

    /// Which runs are marked, stated as the one rule it is: a run under a
    /// schema ends its own turn on the `StructuredOutput` call, so it needs no
    /// hook; a run without one does.
    @Test("a run under a json-schema ends its own turn; a work brief does not")
    func onlySchemaRunsEndTheirOwnTurn() {
        #expect(AgentConversation.endsItsOwnTurn(args: ["-p", "--output-format", "stream-json", "--json-schema", "{}"]))
        #expect(!AgentConversation.endsItsOwnTurn(args: ["-p", "--output-format", "stream-json", "--model", "claude-opus-5"]))
    }

    // MARK: - Helpers

    private func json(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// The decision itself, two envelopes deep.
    private func responseBody(_ line: String) -> [String: Any]? {
        guard let object = json(line),
              let response = object["response"] as? [String: Any] else { return nil }
        return response["response"] as? [String: Any]
    }
}
