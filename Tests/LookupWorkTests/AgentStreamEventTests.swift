import Foundation
import Testing
@testable import Base

// VOI-28: the raw stream tap. `AgentStreamEvent.decode` sits BESIDE
// `AgentProtocol.decode` and `LookupActivity.describe` — it keeps every event
// the stream carries rather than reducing it to a sentence, and it must never
// change what those two produce.

@Suite("AgentStreamEvent")
struct AgentStreamEventTests {
    @Test("an assistant message with two blocks decodes to two events, in order")
    func assistantBlocks() {
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"consider the runner"},{"type":"tool_use","id":"toolu_01","name":"Read","input":{"file_path":"/x/LookupRunner.swift"}}]}}"#
        let events = AgentStreamEvent.decode(line: line)
        #expect(events.count == 2)
        #expect(events[0].kind == .thinking(text: "consider the runner"))
        #expect(events[1].kind == .toolUse(id: "toolu_01", name: "Read", inputJSON: #"{"file_path":"/x/LookupRunner.swift"}"#))
    }

    @Test("a user message carrying a tool_result decodes with its tool id and error flag")
    func toolResult() {
        let line = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_01","content":"file contents","is_error":false}]}}"#
        #expect(AgentStreamEvent.decode(line: line).map(\.kind) == [.toolResult(toolUseID: "toolu_01", text: "file contents", isError: false)])
    }

    @Test("result, system and unknown lines each decode to one event")
    func terminalAndUnknown() {
        #expect(AgentStreamEvent.decode(line: #"{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.01,"result":"done"}"#).map(\.kind) == [.result(isError: false, costUSD: 0.01, text: "done")])
        #expect(AgentStreamEvent.decode(line: #"{"type":"system","subtype":"init"}"#).map(\.kind) == [.system(subtype: "init")])
        #expect(AgentStreamEvent.decode(line: #"{"type":"rate_limit_event"}"#).map(\.kind) == [.unknown(type: "rate_limit_event")])
        #expect(AgentStreamEvent.decode(line: "not json").isEmpty)
    }

    @Test("a can_use_tool control_request decodes to permission; any other subtype is unknown")
    func controlRequestGate() {
        let canUseTool = #"{"type":"control_request","request_id":"req-7","request":{"subtype":"can_use_tool","tool_name":"Bash","display_name":"Bash","input":{"command":"ls"},"description":"ls","permission_suggestions":[],"tool_use_id":"toolu_01ABC"}}"#
        #expect(AgentStreamEvent.decode(line: canUseTool).map(\.kind) == [.permission(tool: "Bash")])

        let initialize = #"{"type":"control_request","request_id":"init-1","request":{"subtype":"initialize","hooks":{}}}"#
        #expect(AgentStreamEvent.decode(line: initialize).map(\.kind) == [.unknown(type: "control_request")])
    }

    @Test("text is clipped at maxTextLength, never dropped")
    func clipping() {
        // 310e6d8d (geui#187): the agent's own text keeps up to maxAgentTextLength.
        let long = String(repeating: "x", count: AgentStreamEvent.maxAgentTextLength + 50)
        let line = #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(long)"}]}}"#
        guard case let .text(text) = AgentStreamEvent.decode(line: line).first?.kind else { Issue.record("no text event"); return }
        #expect(text.count == AgentStreamEvent.maxAgentTextLength)
    }

    @Test("the recorded lookup decodes with at least one tool use, one text and one result")
    func fixture() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agent-stream/lookup-1.jsonl")
        let events = try AgentStreamEvent.load(fixture: url)
        #expect(events.contains { if case .toolUse = $0.kind { true } else { false } })
        #expect(events.contains { if case .text = $0.kind { true } else { false } })
        #expect(events.contains { if case .result = $0.kind { true } else { false } })
    }

    @Test("the activity reducer is untouched: the same line still yields the same sentence")
    func reducerUnchanged() {
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t","name":"Read","input":{"file_path":"/x/LookupRunner.swift"}}]}}"#
        #expect(LookupActivity.describe(claudeLine: line) == "Reading LookupRunner.swift")
    }

    // MARK: - Only the agent's own words are text (VOI-139)

    /// What went wrong on 2026-09-13, run `4900b090`: the model ended its turn
    /// to wait for a background agent, the CLI injected a `user` message
    /// reading "[structured-output-enforce] You MUST call the StructuredOutput
    /// tool to complete this request", and because a `user` message decoded to
    /// `.text` exactly as an `assistant` one did, that sentence landed in the
    /// partial answer and was read aloud to the person as what the agent had
    /// found.
    ///
    /// A `user` message is never the agent speaking. Its tool results are the
    /// raw material of the answer and still decode; nothing else on it does.
    @Test("a user message's text block yields no text event")
    func userTextIsNotTheAgentsWords() {
        let line = #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[structured-output-enforce] You MUST call the StructuredOutput tool to complete this request. Call this tool now."}]}}"#
        #expect(AgentStreamEvent.decode(line: line).isEmpty)
    }

    @Test("a user message's thinking block yields nothing, and a tool_result beside it still decodes")
    func userThinkingIsDroppedAndToolResultSurvives() {
        let line = #"{"type":"user","message":{"role":"user","content":[{"type":"thinking","thinking":"not the agent"},{"type":"text","text":"nor this"},{"type":"tool_result","tool_use_id":"toolu_9","content":"ok","is_error":false}]}}"#
        #expect(AgentStreamEvent.decode(line: line).map(\.kind) == [.toolResult(toolUseID: "toolu_9", text: "ok", isError: false)])
    }

    @Test("an assistant text block is still a text event")
    func assistantTextStillDecodes() {
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"The runner keeps one clock."}]}}"#
        #expect(AgentStreamEvent.decode(line: line).map(\.kind) == [.text(text: "The runner keeps one clock.")])
    }

    /// The recorded tail of a real `--json-schema` run carries the injected
    /// prompt on its own `user` line. Nothing in it may reach a text event.
    @Test("the recorded end-of-turn stream carries no injected prompt as text")
    func fixtureCarriesNoInjectedPrompt() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agent-stream/structured-output-end-of-turn.jsonl")
        let events = try AgentStreamEvent.load(fixture: url)
        let spoken = events.compactMap { event -> String? in
            if case let .text(text) = event.kind { return text }
            return nil
        }
        #expect(!spoken.contains { $0.contains("structured-output-enforce") },
                "the CLI's own instruction to the model was decoded as the agent's words")
        #expect(events.contains { if case .toolResult = $0.kind { true } else { false } },
                "the tool results on those same user lines must still decode")
    }

    /// Belt and braces for the same sentence arriving some other way — echoed
    /// into an assistant block by the model, say. The agent's own words before
    /// it are kept; text that merely looks similar is left alone.
    @Test("an enforcement sentence riding an assistant block is stripped from the text")
    func enforcementSentenceIsStripped() {
        let bracketed = #"{"type":"assistant","message":{"content":[{"type":"text","text":"The idle rule killed it. [structured-output-enforce] You MUST call the StructuredOutput tool to complete this request. Call this tool now."}]}}"#
        #expect(AgentStreamEvent.decode(line: bracketed).map(\.kind) == [.text(text: "The idle rule killed it.")])

        let bare = #"{"type":"assistant","message":{"content":[{"type":"text","text":"The idle rule killed it.\nYou MUST call the StructuredOutput tool to complete this request."}]}}"#
        #expect(AgentStreamEvent.decode(line: bare).map(\.kind) == [.text(text: "The idle rule killed it.")])

        let ordinary = #"{"type":"assistant","message":{"content":[{"type":"text","text":"You must call it before the cap expires."}]}}"#
        #expect(AgentStreamEvent.decode(line: ordinary).map(\.kind) == [.text(text: "You must call it before the cap expires.")])
    }
}
