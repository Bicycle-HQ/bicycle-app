import Foundation
import Testing
@testable import Base
@testable import Runtime

/// A custom endpoint driving the SPOKEN turn, not just the authoring one.
struct CustomEndpointVoiceTests {

    static func body(_ request: HTTPRequest) throws -> [String: Any] {
        let data = try #require(request.body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func credential() -> VoiceCredential {
        VoiceCredential(kind: .customAPIKey, token: "sk-custom",
                        baseURL: "https://api.inceptionlabs.ai")
    }

    // MARK: - The tool schema

    /// Chat completions nests what Responses keeps flat.
    @Test("the chat completions tool shape nests under a function key")
    func toolShapeNestsUnderFunction() throws {
        let tool = try #require(VoiceTool.all.first)
        let json = tool.chatCompletionsJSON

        #expect(json["type"] as? String == "function")
        #expect(json["name"] == nil, "a flat name is the Responses shape and is ignored here")

        let function = try #require(json["function"] as? [String: Any])
        #expect(function["name"] as? String == tool.name)
        #expect(function["description"] as? String == tool.description)
        #expect(function["parameters"] != nil)
    }

    @Test("every tool carries the same schema it does on the other two wires")
    func schemaMatchesTheOtherWires() throws {
        for tool in VoiceTool.all {
            let function = try #require(tool.chatCompletionsJSON["function"] as? [String: Any])
            let parameters = try #require(function["parameters"] as? [String: Any])
            let anthropic = try #require(tool.anthropicJSON["input_schema"] as? [String: Any])
            #expect(NSDictionary(dictionary: parameters) == NSDictionary(dictionary: anthropic))
        }
    }

    // MARK: - The spoken request

    @Test("a spoken turn over a custom endpoint carries the whole tool vocabulary")
    func spokenTurnCarriesEveryTool() throws {
        let request = try VoiceRequest.build(
            credential: Self.credential(),
            context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "what changed")],
            model: "mercury-2.5", streaming: true
        )
        let body = try Self.body(request)
        let tools = try #require(body["tools"] as? [[String: Any]])
        #expect(tools.count == VoiceTool.all.count)
        #expect(request.url.absoluteString == "https://api.inceptionlabs.ai/v1/chat/completions")
        #expect(body["stream"] as? Bool == true)
    }

    /// The context is one assembled string on this wire, the same as Responses: there is no second block for
    /// the cacheable prefix to become, so the split the Anthropic path makes has nowhere to go.
    @Test("the assembled context is the system message")
    func contextIsTheSystemMessage() throws {
        let request = try VoiceRequest.build(
            credential: Self.credential(),
            context: VoiceRequestTests.context(stable: "STABLE\n", volatile: "VOLATILE\n"),
            messages: [ConversationMessage(role: .user, text: "hello")],
            model: "mercury-2.5", streaming: true
        )
        let messages = try #require(try Self.body(request)["messages"] as? [[String: String]])
        #expect(messages.first?["role"] == "system")
        #expect(messages.first?["content"] == "STABLE\nVOLATILE\n")
        #expect(messages.last?["role"] == "user")
        #expect(messages.last?["content"] == "hello")
    }

    /// `required` is spelled as a bare string here, as it is on Responses.
    @Test("a forced tool call is a bare string, and an ordinary turn writes nothing")
    func toolChoiceSpelling() throws {
        let forced = try VoiceRequest.build(
            credential: Self.credential(), context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "look up VOI-95")],
            model: "mercury-2.5", streaming: true, toolChoice: .required
        )
        #expect(try Self.body(forced)["tool_choice"] as? String == "required")

        let ordinary = try VoiceRequest.build(
            credential: Self.credential(), context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "hello")],
            model: "mercury-2.5", streaming: true
        )
        #expect(try Self.body(ordinary)["tool_choice"] == nil)
    }

    // MARK: - Tool calls off the stream

    static func collect(fixture name: String) async throws -> [VoiceDelta] {
        let text = try VoiceStreamTests.fixtureText(name)
        var out: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: VoiceStreamTests.lineStream(text),
                                                  wireFormat: .openAIChatCompletions) {
            out.append(event)
        }
        return out
    }

    /// Arguments arrive fragmented mid-token on every wire this app speaks, so a half-parsed brief is not
    /// something to dispatch.
    @Test("a fragmented tool call is accumulated and emitted once, complete")
    func toolCallIsAccumulatedAndEmittedOnce() async throws {
        let events = try await Self.collect(fixture: "chat-completions-tool-UNVERIFIED")

        let calls = events.compactMap { event -> (String, String)? in
            if case let .toolCall(name, json) = event { return (name, json) }
            return nil
        }
        #expect(calls.count == 1)
        #expect(calls.first?.0 == "send_to_session")
        #expect(calls.first?.1 == #"{"brief":"what changed in VOI-95"}"#)
        #expect(events.last == .finished(stopReason: "tool_calls"))
    }

    /// Two calls in one turn are told apart by their index, not their arrival order: a provider that
    /// interleaves fragments would otherwise glue one call's arguments onto another's name.
    @Test("two calls in one turn are kept apart by index")
    func twoCallsAreKeptApart() async throws {
        let events = try await Self.collect(fixture: "chat-completions-two-tools-UNVERIFIED")
        let calls = events.compactMap { event -> String? in
            if case let .toolCall(name, _) = event { return name }
            return nil
        }
        #expect(calls == ["send_to_session", "draw"])
    }

    // MARK: - The non-streaming reply

    /// `VoiceReply` reads a whole response rather than a stream.
    @Test("a non-streaming reply reads text and a dispatch off the message")
    func nonStreamingReplyIsParsed() throws {
        let json = """
        {"choices":[{"index":0,"message":{"role":"assistant","content":"Starting that now.",
        "tool_calls":[{"id":"c1","type":"function","function":{"name":"send_to_session",
        "arguments":"{\\"brief\\":\\"add the route picker\\"}"}}]},"finish_reason":"tool_calls"}]}
        """
        let reply = try VoiceReply.parse(Data(json.utf8), wireFormat: .openAIChatCompletions)
        #expect(reply.text == "Starting that now.")
        #expect(reply.dispatch?.brief == "add the route picker")
    }

    /// The same rule the other two parsers follow: a dispatch with nothing to do must never become an empty
    /// turn injected into a session the person is watching.
    @Test("a dispatch with an empty brief is refused, not sent")
    func emptyBriefIsRefused() throws {
        let json = """
        {"choices":[{"index":0,"message":{"role":"assistant","content":"",
        "tool_calls":[{"id":"c1","type":"function","function":{"name":"send_to_session",
        "arguments":"{\\"brief\\":\\"\\"}"}}]},"finish_reason":"tool_calls"}]}
        """
        let reply = try VoiceReply.parse(Data(json.utf8), wireFormat: .openAIChatCompletions)
        #expect(reply.dispatch == nil)
        #expect(reply.refusalReason == VoiceReply.emptyBriefRefusal)
    }

    @Test("a provider error in a non-streaming reply is surfaced verbatim")
    func nonStreamingProviderError() {
        let json = #"{"error":{"message":"model `mercury-9` does not exist"}}"#
        #expect(throws: VoiceReply.ParseError.provider(message: "model `mercury-9` does not exist")) {
            try VoiceReply.parse(Data(json.utf8), wireFormat: .openAIChatCompletions)
        }
    }

    // MARK: - Reasoning effort and the ceiling

    /// A TOP-LEVEL field, not nested under a `reasoning` object the way the Responses wire spells the same idea.
    @Test("reasoning_effort is a top-level field on the spoken turn")
    func voiceCarriesReasoningEffort() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .customAPIKey, token: "k",
                                        baseURL: "https://api.inceptionlabs.ai",
                                        effort: .low),
            context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "hello")],
            model: "mercury-2.5", streaming: true
        )
        let body = try Self.body(request)
        #expect(body["reasoning_effort"] as? String == "low")
        #expect(body["reasoning"] == nil, "nesting it is the Responses spelling, ignored here")
    }

    @Test("the authoring turn carries its own effort")
    func authoringCarriesReasoningEffort() throws {
        let request = try VoiceRequest.buildPlain(
            credential: VoiceCredential(kind: .customAPIKey, token: "k",
                                        baseURL: "https://api.inceptionlabs.ai",
                                        effort: .medium),
            system: "RULES", messages: [ConversationMessage(role: .user, text: "write it")],
            model: "mercury-2.5", streaming: true
        )
        #expect(try Self.body(request)["reasoning_effort"] as? String == "medium")
    }

    /// An endpoint that has never heard of the field may refuse the request rather than ignore it, so a
    /// person pointing Canvas at their own vLLM server must be able to send nothing.
    @Test("the endpoint default omits the field entirely on both lanes")
    func endpointDefaultOmitsTheField() throws {
        let credential = VoiceCredential(kind: .customAPIKey, token: "k",
                                         baseURL: "https://example.test/v1")
        let spoken = try VoiceRequest.build(
            credential: credential, context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "hi")],
            model: "m", streaming: true
        )
        #expect(try Self.body(spoken)["reasoning_effort"] == nil)

        let authored = try VoiceRequest.buildPlain(
            credential: credential, system: "R",
            messages: [ConversationMessage(role: .user, text: "hi")],
            model: "m", streaming: true
        )
        #expect(try Self.body(authored)["reasoning_effort"] == nil)
    }

    /// A ceiling where the Responses path deliberately sends none.
    @Test("both lanes send a completion ceiling, and the document gets the larger one")
    func bothLanesCarryACeiling() throws {
        let credential = VoiceCredential(kind: .customAPIKey, token: "k",
                                         baseURL: "https://example.test/v1")
        let spoken = try VoiceRequest.build(
            credential: credential, context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "hi")],
            model: "m", streaming: true
        )
        #expect(try Self.body(spoken)["max_completion_tokens"] as? Int
            == VoiceRequest.chatCompletionsVoiceMaxTokens)

        let authored = try VoiceRequest.buildPlain(
            credential: credential, system: "R",
            messages: [ConversationMessage(role: .user, text: "hi")],
            model: "m", streaming: true
        )
        #expect(try Self.body(authored)["max_completion_tokens"] as? Int
            == VoiceRequest.authoringMaxTokens)
    }

    /// Cerebras is chat-completions compatible but documents `max_tokens`, not OpenAI's `max_completion_tokens`.
    @Test("Cerebras spoken requests use its max_tokens dialect")
    func cerebrasSpokenRequestUsesDocumentedDialect() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .customAPIKey, token: "csk-test",
                                        baseURL: "https://api.cerebras.ai",
                                        effort: .low),
            context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "Hello")],
            model: "qwen-3.8-27b", streaming: true
        )
        let body = try Self.body(request)
        #expect(request.url.absoluteString == "https://api.cerebras.ai/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer csk-test")
        #expect(body["stream"] as? Bool == true)
        #expect(body["reasoning_effort"] as? String == "low")
        #expect(body["max_tokens"] as? Int == VoiceRequest.cerebrasVoiceMaxTokens)
        #expect(body["max_completion_tokens"] == nil)
        #expect(body["realtime"] == nil)
        #expect(body["stream_options"] == nil)
    }

    /// The hosted routes are untouched: they have their own spellings and their own decisions, already made.
    @Test("the hosted wires gain no reasoning_effort field")
    func hostedWiresAreUntouched() throws {
        let anthropic = try VoiceRequest.buildPlain(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            system: "R", messages: [ConversationMessage(role: .user, text: "hi")],
            model: "claude-sonnet-5", streaming: true
        )
        let body = try Self.body(anthropic)
        #expect(body["reasoning_effort"] == nil)
        #expect(body["max_completion_tokens"] == nil)
        #expect(body["max_tokens"] as? Int == VoiceRequest.authoringMaxTokens)
    }
}
