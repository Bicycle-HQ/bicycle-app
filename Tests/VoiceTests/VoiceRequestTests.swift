import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase

/// Building the HTTP request for one voice turn.
struct VoiceRequestTests {

    static func context(stable: String = "STABLE-METADATA\n", volatile: String = "VOLATILE-SUMMARIES\n") -> VoiceContext.Assembled {
        VoiceContext.Assembled(
            prompt: stable + volatile,
            cacheablePrefixLength: stable.count,
            hasFacts: true
        )
    }

    static func body(_ request: HTTPRequest) throws -> [String: Any] {
        let data = try #require(request.body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// The builders still in Runtime (`buildClassifier`, `buildMemoryManager`) return a `URLRequest`.
    static func body(_ request: URLRequest) throws -> [String: Any] {
        try body(HTTPRequest(request))
    }

    // MARK: - Anthropic Messages

    @Test("an Anthropic request targets the Messages endpoint with the version header")
    func anthropicRequestTargetsMessages() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            context: Self.context(), utterance: "what changed today?"
        )

        #expect(request.url.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.method == "POST")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(request.value(forHTTPHeaderField: "content-type") == "application/json")
    }

    /// The two Anthropic credentials authenticate differently, and getting this wrong produces a 401 that
    /// looks like a bad token rather than a bad header.
    @Test("an API key authenticates with x-api-key and an OAuth token with a bearer")
    func anthropicCredentialsUseTheirOwnAuthHeaders() throws {
        let keyed = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            context: Self.context(), utterance: "hi"
        )
        #expect(keyed.value(forHTTPHeaderField: "x-api-key") == "sk-ant-user")
        #expect(keyed.value(forHTTPHeaderField: "Authorization") == nil)

        let oauth = try VoiceRequest.build(
            credential: VoiceCredential(kind: .claudeOAuth, token: "sk-ant-oat"),
            context: Self.context(), utterance: "hi"
        )
        #expect(oauth.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ant-oat")
        #expect(oauth.value(forHTTPHeaderField: "x-api-key") == nil,
                "sending both is how you get an ambiguous auth failure")
    }

    // MARK: - The cache boundary, carried onto the wire

    /// The point of the whole exercise.
    @Test("the cacheable prefix becomes a real cache breakpoint in the system blocks")
    func cacheBoundaryBecomesACacheBreakpoint() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(stable: "STABLE-METADATA\n", volatile: "VOLATILE-SUMMARIES\n"),
            utterance: "hi"
        )

        let system = try #require(try Self.body(request)["system"] as? [[String: Any]],
                                  "system must be an array of blocks, not a bare string")
        #expect(system.count == 2, "one stable block and one volatile block")

        let stable = system[0]
        #expect(stable["text"] as? String == "STABLE-METADATA\n")
        let marker = try #require(stable["cache_control"] as? [String: Any],
                                  "the stable block must carry a cache marker")
        #expect(marker["type"] as? String == "ephemeral")

        let volatilePart = system[1]
        #expect(volatilePart["text"] as? String == "VOLATILE-SUMMARIES\n")
        #expect(volatilePart["cache_control"] == nil,
                "marking the volatile half would cache something that changes every turn")
    }

    /// The split must be exactly at the boundary the context reported, with nothing dropped or duplicated across it.
    @Test("the two system blocks rejoin to exactly the original prompt")
    func systemBlocksLoseNothingAtTheSplit() throws {
        let context = Self.context(stable: "AAA\nBBB\n", volatile: "CCC\nDDD\n")
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: context, utterance: "hi"
        )

        let system = try #require(try Self.body(request)["system"] as? [[String: Any]])
        let rejoined = system.compactMap { $0["text"] as? String }.joined()
        #expect(rejoined == context.prompt, "splitting must not lose or duplicate a character")
    }

    /// A context with no facts yet has nothing stable worth caching, and a zero-length cache block is a
    /// wasted block at best and a rejected request at worst.
    @Test("an empty stable half produces one block rather than an empty cached one")
    func emptyStableHalfIsNotSentAsAnEmptyCachedBlock() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: VoiceContext.Assembled(prompt: "just volatile\n", cacheablePrefixLength: 0, hasFacts: false),
            utterance: "hi"
        )

        let system = try #require(try Self.body(request)["system"] as? [[String: Any]])
        #expect(system.count == 1, "no empty leading block")
        #expect(system[0]["cache_control"] == nil)
    }

    // MARK: - The turn itself

    @Test("a conversational pass can omit the tool vocabulary entirely")
    func toolFreeConversationOmitsTools() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "explain this", streaming: true,
            tools: []
        )
        let body = try Self.body(request)
        #expect(body["tools"] == nil)
        #expect(body["tool_choice"] == nil)
    }

    @Test("a silent action pass advertises only the selected tool")
    func actionPassCarriesOnlySelectedTool() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "route this", streaming: true,
            toolChoice: .required, tools: [.recall]
        )
        let body = try Self.body(request)
        let tools = try #require(body["tools"] as? [[String: Any]])
        #expect(tools.count == 1)
        #expect(tools.first?["name"] as? String == VoiceTool.recall.name)
        #expect(body["tool_choice"] as? [String: String] == ["type": "any"])
    }

    @Test("the spoken utterance is the user message")
    func utteranceBecomesTheUserMessage() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "what did the last turn change?"
        )

        let messages = try #require(try Self.body(request)["messages"] as? [[String: Any]])
        #expect(messages.count == 1)
        #expect(messages[0]["role"] as? String == "user")
        #expect(messages[0]["content"] as? String == "what did the last turn change?")
    }

    /// The model is configurable rather than hard-coded, because the right model for a spoken conversation is
    /// a latency decision that will be retuned once TC2 measures real time-to-first-audio.
    @Test("the model is configurable and defaults to the low-latency choice")
    func modelIsConfigurable() throws {
        let byDefault = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "hi"
        )
        #expect(try Self.body(byDefault)["model"] as? String == VoiceRequest.defaultModel)

        let overridden = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "hi", model: "claude-opus-5"
        )
        #expect(try Self.body(overridden)["model"] as? String == "claude-opus-5")
    }

    // MARK: - OpenAI

    /// The credential decides the transport, so no caller branches on provider names — the property
    /// `VoiceCredential.wireFormat` exists for.
    @Test("an OpenAI credential builds an OpenAI request instead")
    func openAICredentialSelectsTheOpenAITransport() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "sk-openai"),
            context: Self.context(), utterance: "hi"
        )

        #expect(request.url.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-openai")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == nil,
                "an Anthropic header on an OpenAI request means the shapes have been conflated")

        let body = try Self.body(request)
        #expect(body["instructions"] as? String == "STABLE-METADATA\nVOLATILE-SUMMARIES\n",
                "OpenAI takes the whole context as instructions")
        #expect(body["input"] as? String == "hi")
    }

    @Test("a ChatGPT subscription request uses its isolated Responses backend shape")
    func chatGPTSubscriptionUsesItsOwnResponsesBackend() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .chatGPTSubscription, token: ""),
            context: Self.context(), utterance: "hi", model: "gpt-5.4-mini", streaming: true
        )

        #expect(request.url.absoluteString == "https://chatgpt.com/backend-api/wham/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil,
                "the renewable bearer is attached only immediately before send")
        let body = try Self.body(request)
        #expect(body["model"] as? String == "gpt-5.4-mini")
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == true)
        let input = try #require(body["input"] as? [[String: Any]])
        #expect(input.first?["role"] as? String == "user")
    }

    @Test("a ChatGPT request encodes replayed assistant turns as output text")
    func chatGPTHistoryUsesResponseContentTypes() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .chatGPTSubscription, token: ""),
            context: Self.context(),
            messages: [
                ConversationMessage(role: .user, text: "first question"),
                ConversationMessage(role: .assistant, text: "first answer"),
                ConversationMessage(role: .user, text: "follow-up"),
            ],
            model: "gpt-5.6-luna"
        )

        let body = try Self.body(request)
        let input = try #require(body["input"] as? [[String: Any]])
        let assistant = try #require(input[1]["content"] as? [[String: Any]])
        #expect(assistant.first?["type"] as? String == "output_text")
        #expect(body["reasoning"] as? [String: String] == ["effort": "none"])
    }

    // MARK: - The OAuth identity gate

    /// A subscription OAuth token is accepted and then plan-gated on the SHAPE of the request.
    @Test("an OAuth token sends the beta header and leads with the Claude Code identity")
    func oauthRequestsCarryTheIdentityGate() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .claudeOAuth, token: "sk-ant-oat01-x"),
            context: Self.context(), utterance: "hi"
        )

        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")

        let system = try #require(try Self.body(request)["system"] as? [[String: Any]])
        #expect(system.first?["text"] as? String == VoiceRequest.claudeCodeIdentity,
                "the identity block must come FIRST or the request is gated")
    }

    /// An API key needs none of it, and sending it anyway would be impersonation with no purpose — the
    /// sanctioned path is not gated.
    @Test("an API key sends neither the beta header nor the identity block")
    func apiKeyRequestsCarryNoIdentityGate() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-api03-x"),
            context: Self.context(), utterance: "hi"
        )

        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == nil)
        let system = try #require(try Self.body(request)["system"] as? [[String: Any]])
        #expect(system.first?["text"] as? String != VoiceRequest.claudeCodeIdentity)
    }

    /// The identity block must not cost the cache breakpoint.
    @Test("the identity block joins the cached prefix rather than displacing it")
    func identityBlockDoesNotCostTheCachePrefix() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .claudeOAuth, token: "t"),
            context: Self.context(stable: "STABLE-METADATA\n", volatile: "VOLATILE-SUMMARIES\n"),
            utterance: "hi"
        )

        let system = try #require(try Self.body(request)["system"] as? [[String: Any]])
        #expect(system.count == 3, "identity, stable, volatile")
        #expect(system[0]["cache_control"] == nil, "the identity block is not itself the breakpoint")
        #expect(system[1]["text"] as? String == "STABLE-METADATA\n")
        #expect(system[1]["cache_control"] != nil, "the breakpoint sits after the identity, covering both")
        #expect(system[2]["cache_control"] == nil, "the volatile half stays uncached")
    }

    // MARK: - The tool has to actually be sent

    /// `VoiceTool.sendToSession` was defined, given a bias-carrying description, given a schema, and given
    /// tests for both — and never put in a request.
    @Test("the dispatch tool is present in the request the model receives")
    func dispatchToolReachesTheRequest() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "add a retry to the upload path"
        )

        let tools = try #require(try Self.body(request)["tools"] as? [[String: Any]],
                                 "no tools array means the model cannot dispatch, ever")
        #expect(tools.count == VoiceTool.all.count, "the whole vocabulary, every turn (VOI-72)")
        #expect(tools.map { $0["name"] as? String } == VoiceTool.all.map(\.name))
        #expect(tools.allSatisfy { $0["input_schema"] != nil })

        // The bias is the mechanism, so it has to survive the trip.
        let description = try #require(tools[0]["description"] as? String).lowercased()
        #expect(description.contains("if the person explicitly asks"))
        #expect(description.contains("answer the part already established by the conversation"))
        #expect(description.contains("bicycle reads the brief"))
        #expect(description.contains("do not announce, promise, or ask permission"))
    }

    /// OpenAI takes a different tool shape, and sending an Anthropic one would be silently ignored — the same
    /// failure, one wire format over.
    @Test("an OpenAI request carries the tool in OpenAI's own shape")
    func openAIRequestAlsoCarriesTheTool() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            context: Self.context(), utterance: "add a retry"
        )

        let tools = try #require(try Self.body(request)["tools"] as? [[String: Any]])
        #expect(tools.count == VoiceTool.all.count, "the whole vocabulary, every turn (VOI-72)")
        #expect(tools.map { $0["name"] as? String } == VoiceTool.all.map(\.name))
        #expect(tools.allSatisfy { $0["parameters"] != nil }, "OpenAI names the schema `parameters`, not `input_schema`")
    }

    // MARK: - Default model

    // MARK: - Streaming (B4: consumed by VoiceStream.events)

    /// `streaming` defaults to `false` so every caller predating B4 is unaffected — the body carries no
    /// `stream` key at all rather than an explicit `false`, matching what those callers already send.
    @Test("streaming defaults to off and the body carries no stream key")
    func streamingDefaultsToOff() throws {
        let anthropic = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "hi"
        )
        #expect(try Self.body(anthropic)["stream"] == nil)

        let openAI = try VoiceRequest.build(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            context: Self.context(), utterance: "hi"
        )
        #expect(try Self.body(openAI)["stream"] == nil)
    }

    /// `VoiceStream.events` (B4) reads an SSE stream, not one buffered body — this is the flag that asks the
    /// provider for that shape, on both wire paths.
    @Test("streaming: true asks for an SSE stream on both wire paths")
    func streamingTrueRequestsSSEOnBothPaths() throws {
        let anthropic = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "hi", streaming: true
        )
        #expect(try Self.body(anthropic)["stream"] as? Bool == true)

        let openAI = try VoiceRequest.build(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            context: Self.context(), utterance: "hi", streaming: true
        )
        #expect(try Self.body(openAI)["stream"] as? Bool == true)
    }

    // MARK: - No practical cap on the reply

    /// `max_tokens` is REQUIRED by the Anthropic Messages API, so it is sent at 8192 — the smallest maximum
    /// output length among current Claude models, i.e. the highest value guaranteed valid for every model
    /// this app can be pointed at.
    @Test("the Anthropic body's max_tokens is the model's ceiling, not a product cap")
    func anthropicMaxTokensIsTheModelCeiling() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "draw the six stages"
        )
        #expect(try Self.body(request)["max_tokens"] as? Int == 8192)
        #expect(VoiceRequest.anthropicMaxTokens == 8192)
    }

    /// The Responses API's cap is optional and defaults to unlimited, unlike Anthropic's mandatory field — so
    /// the fix here is to send nothing at all, not a large number.
    @Test("the OpenAI Responses body carries no output-token cap at all")
    func openAIRequestCarriesNoOutputCap() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            context: Self.context(), utterance: "draw the six stages"
        )
        let body = try Self.body(request)
        #expect(body["max_output_tokens"] == nil)
        #expect(body["max_tokens"] == nil)
    }

    @Test("the voice loop's default model is the one the latency budget was measured against")
    func defaultModelIsHaiku() {
        // Not a preference.
        #expect(VoiceRequest.defaultModel == "claude-haiku-4-5")
    }

    // MARK: - BuildPlain (the authoring path: no tools)

    /// The authoring job writes a document; it has nothing to dispatch.
    @Test("a plain Anthropic request advertises no tools at all")
    func plainAnthropicRequestHasNoTools() throws {
        let request = try VoiceRequest.buildPlain(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            system: "HOUSE RULES",
            messages: [ConversationMessage(role: .user, text: "write the document")],
            model: "claude-sonnet-5", streaming: true
        )
        let body = try Self.body(request)
        #expect(body["tools"] == nil)
        #expect(body["stream"] as? Bool == true)
        #expect(body["model"] as? String == "claude-sonnet-5")
        #expect(body["max_tokens"] as? Int == VoiceRequest.authoringMaxTokens)
    }

    /// 9 September: an authoring call to Sonnet 5 on a 22,687-token input came back `stop=max_tokens` with zero text.
    @Test("the authoring body carries its own ceiling, and the voice reply keeps 8192")
    func plainAnthropicRequestUsesTheAuthoringCeiling() throws {
        let request = try VoiceRequest.buildPlain(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            system: "HOUSE RULES",
            messages: [ConversationMessage(role: .user, text: "explain the ten hunks")],
            model: "claude-sonnet-5", streaming: true
        )
        #expect(try Self.body(request)["max_tokens"] as? Int == 64000)
        #expect(VoiceRequest.authoringMaxTokens == 64000)

        let voice = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "what changed"
        )
        #expect(try Self.body(voice)["max_tokens"] as? Int == 8192)
        #expect(VoiceRequest.anthropicMaxTokens == 8192)
    }

    /// The house rules plus OpenUI's own 15 kB prompt are the same bytes on every authoring turn of a session.
    @Test("a plain Anthropic request sends the system prompt as one cached block")
    func plainAnthropicRequestCachesTheSystemPrompt() throws {
        let request = try VoiceRequest.buildPlain(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            system: "HOUSE RULES", messages: [ConversationMessage(role: .user, text: "go")],
            model: "m", streaming: false
        )
        let body = try Self.body(request)
        let system = try #require(body["system"] as? [[String: Any]])
        #expect(system.count == 1)
        #expect(system[0]["text"] as? String == "HOUSE RULES")
        #expect(system[0]["type"] as? String == "text")
        #expect((system[0]["cache_control"] as? [String: String])?["type"] == "ephemeral")
        #expect(body["stream"] == nil, "streaming: false must not ask for a stream")
    }

    /// Same plan gate as the voice path: without this exact block leading the system field, an OAuth token
    /// answers 429 on every tier above Haiku — and the authoring job is the one that wants a bigger model.
    @Test("a plain OAuth request still leads with the Claude Code identity")
    func plainAnthropicOAuthRequestKeepsTheIdentityBlock() throws {
        let request = try VoiceRequest.buildPlain(
            credential: VoiceCredential(kind: .claudeOAuth, token: "sk-ant-oat"),
            system: "HOUSE RULES", messages: [ConversationMessage(role: .user, text: "go")],
            model: "m", streaming: true
        )
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ant-oat")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")

        let oauthBody = try Self.body(request)
        let system = try #require(oauthBody["system"] as? [[String: Any]])
        #expect(system.first?["text"] as? String == VoiceRequest.claudeCodeIdentity)
        #expect(system.count == 2)
        #expect(system[1]["cache_control"] != nil, "the cached block is the big one, not the one sentence")
    }

    @Test("a plain OpenAI Responses request mirrors the voice body minus tools")
    func plainOpenAIRequestHasNoTools() throws {
        let request = try VoiceRequest.buildPlain(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            system: "HOUSE RULES", messages: [ConversationMessage(role: .user, text: "go")],
            model: "gpt-5", streaming: true
        )
        #expect(request.url.absoluteString == "https://api.openai.com/v1/responses")
        let body = try Self.body(request)
        #expect(body["tools"] == nil)
        #expect(body["instructions"] as? String == "HOUSE RULES")
        #expect(body["input"] as? String == "go")
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == true)
    }

    // MARK: - Forcing a tool call

    /// Every ordinary turn must stay byte-for-byte what it was.
    @Test("no tool choice is sent on any wire unless one is asked for")
    func toolChoiceIsAbsentByDefault() throws {
        let anthropic = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "what changed today"
        )
        let anthropicBody = try Self.body(anthropic)
        #expect(anthropicBody["tool_choice"] == nil)

        let openAI = try VoiceRequest.build(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            context: Self.context(), utterance: "what changed today"
        )
        let openAIBody = try Self.body(openAI)
        #expect(openAIBody["tool_choice"] == nil)

        let chatGPT = try VoiceRequest.build(
            credential: VoiceCredential(kind: .chatGPTSubscription, token: ""),
            context: Self.context(), utterance: "what changed today", model: "gpt-5.6-luna"
        )
        let chatGPTBody = try Self.body(chatGPT)
        #expect(chatGPTBody["tool_choice"] == nil)
    }

    /// The two wires spell the same instruction differently, and sending one spelling on the other's wire is
    /// accepted-and-ignored rather than rejected — the same class of silent defect as sending Anthropic's
    /// `input_schema` to OpenAI.
    @Test("a forced tool choice is any on the Anthropic wire and required on both Responses wires")
    func forcedToolChoiceUsesEachWiresSpelling() throws {
        let anthropic = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), utterance: "merge it", toolChoice: .required
        )
        let anthropicChoice = try #require(try Self.body(anthropic)["tool_choice"] as? [String: String])
        #expect(anthropicChoice == ["type": "any"])

        let openAI = try VoiceRequest.build(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            context: Self.context(), utterance: "merge it", toolChoice: .required
        )
        let openAIChoice = try Self.body(openAI)["tool_choice"] as? String
        #expect(openAIChoice == "required")

        let chatGPT = try VoiceRequest.build(
            credential: VoiceCredential(kind: .chatGPTSubscription, token: ""),
            context: Self.context(), utterance: "merge it", model: "gpt-5.6-luna", toolChoice: .required
        )
        let chatGPTChoice = try Self.body(chatGPT)["tool_choice"] as? String
        #expect(chatGPTChoice == "required")
    }

    @Test("forcing a tool changes nothing else about the body")
    func forcedToolChoiceLeavesTheRestOfTheBodyAlone() throws {
        let messages = [
            ConversationMessage(role: .user, text: "merge PR 22 into develop"),
            ConversationMessage(role: .assistant, text: "I'll send that to the coding session."),
        ]
        let plain = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), messages: messages, streaming: true
        )
        let forced = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: Self.context(), messages: messages, streaming: true, toolChoice: .required
        )

        var forcedBody = try Self.body(forced)
        #expect(forcedBody["tool_choice"] != nil)
        forcedBody.removeValue(forKey: "tool_choice")
        let plainBody = try Self.body(plain)
        #expect(NSDictionary(dictionary: forcedBody).isEqual(to: plainBody),
                "the retry must be the SAME request, plus one field")
    }

    // MARK: - Shared per-wire-format body defaults

    /// The classifier was the one Responses builder that did not send `store: false`, so every classifier
    /// call over an OpenAI API key had its response retained server-side.
    @Test("the classifier body on the OpenAI Responses wire is stateless")
    func classifierOnOpenAIResponsesDoesNotStore() throws {
        let request = try VoiceRequest.buildClassifier(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "sk-proj-not-real"),
            model: "gpt-4.1-mini",
            instructions: "answer in one word",
            message: "hello"
        )

        let body = try Self.body(request)
        #expect(body["store"] as? Bool == false)
    }

    /// Every builder for a wire format, through one list, so the next dropped default fails here rather than
    /// on the wire.
    @Test("every builder on a Responses wire format carries the shared defaults")
    func everyResponsesBuilderCarriesTheSharedDefaults() throws {
        let credentials = [
            VoiceCredential(kind: .openAIAPIKey, token: "sk-proj-not-real"),
            VoiceCredential(kind: .chatGPTSubscription, token: ""),
        ]
        for credential in credentials {
            let builders: [(String, () throws -> HTTPRequest)] = [
                ("build", {
                    try VoiceRequest.build(
                        credential: credential, context: Self.context(),
                        utterance: "hi", model: "m")
                }),
                ("buildPlain", {
                    try VoiceRequest.buildPlain(
                        credential: credential, system: "s",
                        messages: [ConversationMessage(role: .user, text: "hi")],
                        model: "m", streaming: true)
                }),
                ("buildMemoryManager", {
                    HTTPRequest(try VoiceRequest.buildMemoryManager(
                        credential: credential, system: "s", user: "hi",
                        model: "m", effort: "low"))
                }),
                ("buildClassifier", {
                    HTTPRequest(try VoiceRequest.buildClassifier(
                        credential: credential, model: "m",
                        instructions: "s", message: "hi"))
                }),
            ]
            for (name, build) in builders {
                let where_ = "\(name) on \(credential.wireFormat.rawValue)"
                let body = try Self.body(try build())
                #expect(body["model"] as? String == "m", "\(where_) must name its model")
                #expect(body["store"] as? Bool == false, "\(where_) must be stateless")
            }
        }
    }
}
