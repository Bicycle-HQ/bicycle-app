import Foundation
import Testing
@testable import Base

/// Reading a model's response, and deciding whether it asked to dispatch.
struct VoiceReplyTests {

    static func anthropicBody(_ content: String) -> Data {
        Data("""
        {"id":"msg_1","type":"message","role":"assistant","model":"claude-sonnet-5",
         "content":\(content),"stop_reason":"end_turn"}
        """.utf8)
    }

    // MARK: - Plain answers

    @Test("an Anthropic text response reads back as spoken text")
    func anthropicTextResponse() throws {
        let reply = try VoiceReply.parse(
            Self.anthropicBody(#"[{"type":"text","text":"The last turn renamed the coordinator."}]"#),
            wireFormat: .anthropicMessages
        )

        #expect(reply.text == "The last turn renamed the coordinator.")
        #expect(reply.dispatch == nil, "a plain answer must not look like a dispatch")
    }

    /// A response can arrive as several text blocks; joining them wrongly produces answers with words fused
    /// together, which is obvious when spoken aloud and easy to miss when read.
    @Test("multiple text blocks are joined without fusing words together")
    func multipleTextBlocksJoinCleanly() throws {
        let reply = try VoiceReply.parse(
            Self.anthropicBody(#"[{"type":"text","text":"First sentence."},{"type":"text","text":"Second sentence."}]"#),
            wireFormat: .anthropicMessages
        )

        #expect(reply.text == "First sentence. Second sentence.")
    }

    @Test("an OpenAI response reads back as spoken text")
    func openAITextResponse() throws {
        let body = Data(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"Nothing changed."}]}]}"#.utf8)

        let reply = try VoiceReply.parse(body, wireFormat: .openAIResponses)

        #expect(reply.text == "Nothing changed.")
        #expect(reply.dispatch == nil)
    }

    /// A body that is not the shape expected has to fail as a named error, not as an empty answer.
    @Test("an unrecognised body fails loudly rather than resolving to silence")
    func malformedBodyIsAnError() {
        #expect(throws: VoiceReply.ParseError.self) {
            try VoiceReply.parse(Data(#"{"unexpected":true}"#.utf8), wireFormat: .anthropicMessages)
        }
    }

    /// An API error body must surface its message.
    @Test("an API error body surfaces the provider's own message")
    func apiErrorSurfacesItsMessage() {
        let body = Data(#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.utf8)

        #expect(throws: VoiceReply.ParseError.provider(message: "invalid x-api-key")) {
            try VoiceReply.parse(body, wireFormat: .anthropicMessages)
        }
    }

    // MARK: - Dispatch

    @Test("a dispatch tool call reads back as a dispatch with its brief")
    func dispatchToolCallIsRecognised() throws {
        let reply = try VoiceReply.parse(
            Self.anthropicBody("""
            [{"type":"text","text":"Sending that over."},
             {"type":"tool_use","id":"tu_1","name":"send_to_session",
              "input":{"brief":"add a retry to the upload path"}}]
            """),
            wireFormat: .anthropicMessages
        )

        let dispatch = try #require(reply.dispatch, "the tool call must be recognised")
        #expect(dispatch.brief == "add a retry to the upload path")
        #expect(reply.text == "Sending that over.", "the spoken half is still spoken")
    }

    /// A dispatch with no brief must not become an empty turn injected into a live session.
    @Test("a dispatch call with a blank brief is refused rather than sent empty")
    func blankBriefIsRefused() throws {
        let reply = try VoiceReply.parse(
            Self.anthropicBody("""
            [{"type":"tool_use","id":"tu_1","name":"send_to_session","input":{"brief":"   "}}]
            """),
            wireFormat: .anthropicMessages
        )

        #expect(reply.dispatch == nil, "an empty brief is not a dispatch")
        #expect(reply.refusalReason != nil, "and the reason has to be reportable")
    }

    // MARK: - The vocabulary: one brief tool, one gate
    // Each collapse removed the same thing: a description the request paid for on every turn so the model
    // could pick between outcomes that differ in nothing it is placed to judge.

    @Test("the brief tool keeps its exact schema")
    func existingSchemasUnchanged() throws {
        func keys(_ tool: VoiceTool) throws -> Set<String> {
            let schema = try #require(tool.anthropicJSON["input_schema"] as? [String: Any])
            return Set(try #require(schema["properties"] as? [String: Any]).keys)
        }
        // The former `agent` field is deliberately absent: the board's persisted harness owns that choice.
        #expect(try keys(.sendToSession)
                == ["brief", "understood", "reader",
                    "form", "said", "intent"])
    }

    // MARK: -: who is asking

    /// An author told nobody is asking writes for whoever it last imagined, and the only party that knows who
    /// is asking is the model that has been listening to this board all session.
    @Test("send_to_session offers reader as an optional string, in all three wire shapes")
    func readerIsOptionalOnTheBriefTool() throws {
        let tool = VoiceTool.sendToSession
        let shapes = [
            try #require(tool.anthropicJSON["input_schema"] as? [String: Any]),
            try #require(tool.openAIJSON["parameters"] as? [String: Any]),
            try #require((tool.chatCompletionsJSON["function"] as? [String: Any])?["parameters"]
                            as? [String: Any]),
        ]
        for schema in shapes {
            let properties = try #require(schema["properties"] as? [String: Any])
            let reader = try #require(properties[VoiceTool.readerKey] as? [String: Any],
                                      "the reader must be sayable on every wire")
            #expect(reader["type"] as? String == "string")
            #expect(reader["description"] as? String == Self.readerDescription)
            let required = try #require(schema["required"] as? [String])
            #expect(!required.contains(VoiceTool.readerKey),
                    "required would make a first question impossible to ask")
        }
    }

    /// The description is the mechanism, like the tool's own.
    @Test("the reader description asks for the two lines, and for silence on a first question")
    func readerDescriptionIsTheMechanism() {
        #expect(VoiceTool.readerDescription == Self.readerDescription)
    }

    /// "leave it out when nothing is known" read as permission to leave it out, and the field arrived empty
    /// on questions the listener had plenty to say about.
    @Test("the reader description asks for two lines whenever the question is about how something works")
    func readerDescriptionAsksForIt() {
        #expect(VoiceTool.readerDescription
            .contains("Always fill this in when the question is about how something works"))
    }

    private static let readerDescription = """
        Two short lines about who is asking, for the author who will draw \
        the answer: what this person asked earlier on this board and what \
        they already seem to know, and the kind of question this is. Always \
        fill this in when the question is about how something works; leave \
        it out only for a board's first factual question.
        """

    // MARK: - The form they asked for, and their own words

    /// The listener hears the verb and is the only party that hears the words.
    @Test("the brief tool offers form as an enum of five and said as a string, both optional")
    func formAndSaidAreOnTheBriefTool() throws {
        let tool = VoiceTool.sendToSession
        let shapes = [
            try #require(tool.anthropicJSON["input_schema"] as? [String: Any]),
            try #require(tool.openAIJSON["parameters"] as? [String: Any]),
            try #require((tool.chatCompletionsJSON["function"] as? [String: Any])?["parameters"]
                            as? [String: Any]),
        ]
        for schema in shapes {
            let props = try #require(schema["properties"] as? [String: Any])
            let form = try #require(props[VoiceTool.formKey] as? [String: Any])
            #expect(form["type"] as? String == "string")
            #expect(form["enum"] as? [String] == ["walk", "picture", "compare", "what-if", "answer"])
            let said = try #require(props[VoiceTool.saidKey] as? [String: Any])
            #expect(said["type"] as? String == "string")
            let required = try #require(schema["required"] as? [String])
            #expect(!required.contains(VoiceTool.formKey))
            #expect(!required.contains(VoiceTool.saidKey))
        }
    }

    /// The description is the mechanism: it names the verbs that map to each form, because a model asked to
    /// classify without examples returns the same form every time.
    @Test("the form description names the verbs, and said asks for their own words")
    func formAndSaidDescriptionsAreTheMechanism() {
        #expect(VoiceTool.formDescription == Self.formDescription)
        #expect(VoiceTool.saidDescription
                == "Their question in their own words, as you heard it. Never rephrase.")
    }

    private static let formDescription = """
        How they asked to understand it, from the verb they used: walk (\"walk me through\", \
        \"step by step\", \"take an example\"), picture (\"show me\", \"draw\", \"what does it look like\"), \
        compare (\"versus\", \"difference\", \"which is better\"), what-if (\"what if\", \"how does X change with Y\"), \
        answer (a fact or a number). Leave it out when the question did not say.
        """

    /// Older/cached calls can still arrive with the former field while an app update is in flight.
    @Test("legacy agent fields remain parseable, and anything unreadable is Claude")
    func verbMapping() throws {
        #expect(VoiceTool.verb(in: [VoiceTool.agentKey: "codex"]) == .codex)
        #expect(VoiceTool.verb(in: [VoiceTool.agentKey: "Codex"]) == .codex)
        #expect(VoiceTool.verb(in: [VoiceTool.agentKey: "claude"]) == .claude)
        #expect(VoiceTool.verb(in: [:]) == .claude)
        #expect(VoiceTool.verb(in: [VoiceTool.agentKey: ""]) == .claude)
        // The five-verb names, and the two old tool names, are gone rather than aliased — none of them is an
        // agent, so none of them may silently select one.
        for stale in ["search_code", "read_web", "call_mcp", "look_up", "hand_to_codex"] {
            #expect(VoiceTool.verb(in: [VoiceTool.agentKey: stale]) == .claude,
                    "\(stale) is not an agent")
        }
        let schema = try #require(VoiceTool.sendToSession.anthropicJSON["input_schema"] as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(properties[VoiceTool.agentKey] == nil)
    }

    /// The description is the mechanism — the words a test pins are the ones that steer the model.
    @Test("the brief tool names the whole range it can reach, without narrating departure")
    func verbDescriptionsCarryTheirBias() {
        let text = VoiceTool.sendToSession.description.lowercased()
        #expect(text.contains("code") && text.contains("web") && text.contains("connected-system"),
                "the shared work session covers project, connected-system and web evidence")
        #expect(text.contains("authorized tools"),
                "the user's own permissions, not Canvas's (owner's call, 2026-08-29)")
        #expect(text.contains("saved harness"), "the board, not the model, chooses the agent")
        #expect(text.contains("do not announce"),
                "tool status belongs to Canvas, not a stock spoken departure")
    }

    @Test("the brief tool tells the model not to judge the consequence itself")
    func theToolLeavesTheJudgementToTheFloor() {
        let text = VoiceTool.sendToSession.description.lowercased()
        #expect(!text.contains("look_up"), "the tool it used to point at is gone")
        #expect(text.contains("bicycle reads the brief"),
                "say who decides, and what they decide from")
        #expect(text.contains("undone"), "and what the decision is about")
    }

    /// Tool narration is a false promise until Canvas has presented real state; the description therefore
    /// forbids it rather than asking for a canned departure sentence.
    @Test("the tool description forbids narrating action without the call")
    func departureForbidsAnEmptyPromise() {
        let description = VoiceTool.sendToSession.description.lowercased()
        #expect(description.contains("do not announce, promise, or ask permission"),
                "the model must not turn a tool choice into a spoken hand-off")
        #expect(description.contains("never claim that work was sent"),
                "a real tool call, not prose, is the only evidence of action")
        #expect(description.contains("bicycle, not you, asks \"shall i go ahead?\""),
                "the gate's question is the gate's to ask, and say who asks it")
    }

    @Test("every tool serialises in both wire shapes with a required brief")
    func everyToolSerialises() throws {
        // The loop selects on the SCHEMA rather than on a list of names, so a fourth tool is classified by
        // what it takes rather than by whether someone remembered to add it here.
        for tool in VoiceTool.all where tool.schema == .brief {
            let anthropic = tool.anthropicJSON
            #expect(anthropic["name"] as? String == tool.name)
            let schema = try #require(anthropic["input_schema"] as? [String: Any])
            let required = try #require(schema["required"] as? [String])
            #expect(required.contains("brief"))
            #expect(required.contains("understood") == (tool.name == VoiceTool.sendToSession.name),
                    "\(tool.name) required: \(required)")
            #expect(tool.openAIJSON["parameters"] != nil)
        }
    }

    // MARK: -: the model says whether it is a read or a change

    /// Required, for `understood`'s reason: an optional field is one a model skips, and a skipped intent puts
    /// every read back on the floor.
    @Test("the brief tool requires an intent of read or change, in both wire shapes")
    func theBriefToolRequiresAnIntent() throws {
        let schema = try #require(
            VoiceTool.sendToSession.anthropicJSON["input_schema"] as? [String: Any])
        #expect(try #require(schema["required"] as? [String]).contains("intent"))
        let properties = try #require(schema["properties"] as? [String: Any])
        let intent = try #require(properties["intent"] as? [String: Any])
        #expect(intent["type"] as? String == "string")
        #expect(intent["enum"] as? [String] == ["read", "change"])
        let description = try #require(intent["description"] as? String)
        #expect(description.contains("read"))
        #expect(description.contains("change"))

        let openAI = try #require(VoiceTool.sendToSession.openAIJSON["parameters"] as? [String: Any])
        let openAIProperties = try #require(openAI["properties"] as? [String: Any])
        #expect(openAIProperties["intent"] != nil,
                "the OpenAI shape must not drift from the Anthropic one")
    }

    // MARK: -: the restatement is a required input, not a nicety

    /// Beat 3 — "proves it understood you, before it goes".
    @Test("the brief tool requires a spoken restatement alongside the brief, in both wire shapes")
    func dispatchRequiresAnUnderstanding() throws {
        let anthropic = VoiceTool.sendToSession.anthropicJSON
        let schema = try #require(anthropic["input_schema"] as? [String: Any])
        #expect(schema["required"] as? [String] == ["brief", "understood", "intent"])
        let properties = try #require(schema["properties"] as? [String: Any])
        let understood = try #require(properties["understood"] as? [String: Any])
        #expect(understood["type"] as? String == "string")

        let openAI = try #require(VoiceTool.sendToSession.openAIJSON["parameters"] as? [String: Any])
        #expect(openAI["required"] as? [String] == ["brief", "understood", "intent"])
        let openAIProperties = try #require(openAI["properties"] as? [String: Any])
        #expect(openAIProperties["understood"] != nil, "the OpenAI shape must not drift from the Anthropic one")
    }

    /// The field's description is the mechanism, exactly as the tool's own description is: it is what makes
    /// the model write a sentence a person can hear rather than a paraphrase of the brief it is about to
    /// type.
    @Test("the restatement's description asks for spoken understanding, in the user's terms")
    func understoodDescriptionCarriesItsBias() throws {
        let schema = try #require(VoiceTool.sendToSession.anthropicJSON["input_schema"] as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: Any])
        let understood = try #require(properties["understood"] as? [String: Any])
        let text = try #require(understood["description"] as? String).lowercased()

        #expect(text.contains("spoken") || text.contains("say"), "it is heard, not read")
        #expect(text.contains("own terms") || text.contains("their terms"), "in the user's words, not the agent's")
        #expect(text.contains("why"), "what you are about to have done AND why you think that is what they want")
        #expect(text.contains("hear"), "it must say this is what they hear before anything runs")
    }

    @Test("a dispatch tool call carries the restatement through to the reply")
    func dispatchToolCallCarriesTheUnderstanding() throws {
        let reply = try VoiceReply.parse(
            Self.anthropicBody("""
            [{"type":"tool_use","id":"tu_1","name":"send_to_session",
              "input":{"brief":"add a retry to the upload path",
                        "understood":"You want the upload to retry when it fails."}}]
            """),
            wireFormat: .anthropicMessages
        )

        let dispatch = try #require(reply.dispatch)
        #expect(dispatch.brief == "add a retry to the upload path")
        #expect(dispatch.understood == "You want the upload to retry when it fails.")
    }

    /// A model that ignores the schema — or a response recorded before the field existed — must still be
    /// dispatchable.
    @Test("a dispatch tool call with no restatement still parses, with an empty one")
    func dispatchToolCallWithoutUnderstandingStillParses() throws {
        let reply = try VoiceReply.parse(
            Self.anthropicBody("""
            [{"type":"tool_use","id":"tu_1","name":"send_to_session",
              "input":{"brief":"add a retry to the upload path"}}]
            """),
            wireFormat: .anthropicMessages
        )

        let dispatch = try #require(reply.dispatch, "a missing restatement is not a missing dispatch")
        #expect(dispatch.understood.isEmpty)
    }

    @Test("an OpenAI function call carries the restatement too, and tolerates its absence")
    func openAIFunctionCallCarriesTheUnderstanding() throws {
        let body = Data(#"""
        {"output":[{"type":"function_call","call_id":"c_1","name":"send_to_session",
          "arguments":"{\"brief\":\"add a retry\",\"understood\":\"You want uploads to retry.\"}"}]}
        """#.utf8)
        let reply = try VoiceReply.parse(body, wireFormat: .openAIResponses)
        #expect(try #require(reply.dispatch).understood == "You want uploads to retry.")

        let older = Data(#"""
        {"output":[{"type":"function_call","call_id":"c_1","name":"send_to_session",
          "arguments":"{\"brief\":\"add a retry\"}"}]}
        """#.utf8)
        let olderReply = try VoiceReply.parse(older, wireFormat: .openAIResponses)
        #expect(try #require(olderReply.dispatch).understood.isEmpty)
    }

    /// The vocabulary's cost, priced: the schema rides on every turn of the conversational path.
    @Test("the whole vocabulary stays under its per-turn token budget")
    func vocabularyStaysUnderBudget() throws {
        let data = try JSONSerialization.data(withJSONObject: VoiceTool.all.map(\.anthropicJSON))
        let approxTokens = data.count / 4
        // The tools sit inside the Anthropic cached prefix,
        // so a static vocabulary is paid once per conversation, not per turn. A seventh tool should move this
        // again on purpose rather than be squeezed in under it.
        #expect(approxTokens <= 2_050, "vocabulary is ~\(approxTokens) tokens per turn; budget is 2050")
    }

    // MARK: - The tool description carries the bias

    /// This is the load-bearing prose of the whole tier, and it is asserted rather than left to review,
    /// because it is the kind of text that gets "tidied" later by someone who does not know it is doing work.
    @Test("the brief tool handles project work and confirmed project questions without making every question a dispatch")
    func toolDescriptionCarriesItsBias() {
        let description = VoiceTool.sendToSession.description.lowercased()

        #expect(description.contains("built") || description.contains("build"), "work is what this is for")
        #expect(description.contains("inspect") && description.contains("verify"),
                "project questions still reach the same tool")
        #expect(description.contains("answer the part already"),
                "known context must be spoken before research is considered")
        #expect(!description.contains("everything goes here"),
                "the old blanket bias over-dispatched answerable questions")
        #expect(!description.contains("do not use it to answer"),
                "the anti-question paragraph belonged to a vocabulary with two tools")
    }

    /// The tool must be sent in the shape the wire expects, or the model never sees it and silently never
    /// dispatches — a failure that looks exactly like good judgement.
    @Test("the dispatch tool serialises with a schema requiring the brief")
    func toolSerialisesWithARequiredBrief() throws {
        let json = VoiceTool.sendToSession.anthropicJSON

        #expect(json["name"] as? String == "send_to_session")
        let schema = try #require(json["input_schema"] as? [String: Any])
        #expect(schema["type"] as? String == "object")
        let required = try #require(schema["required"] as? [String])
        // `understood` joined it; `dispatchRequiresAnUnderstanding` above is what pins that half.
        #expect(required.first == "brief")
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(properties["brief"] != nil)
    }

    // MARK: - Dispatch on the OpenAI wire

    /// `VoiceRequest` sends `VoiceTool.sendToSession.openAIJSON` on this path, so the OpenAI half advertises
    /// the same tool the Anthropic half does — and therefore has to be able to READ a tool call back.
    @Test("an OpenAI function call reads back as a dispatch with its brief")
    func openAIFunctionCallIsRecognised() throws {
        let body = Data(#"""
        {"output":[{"type":"function_call","call_id":"c_1","name":"send_to_session",
          "arguments":"{\"brief\":\"add a retry to the upload path\"}"}]}
        """#.utf8)

        let reply = try VoiceReply.parse(body, wireFormat: .openAIResponses)

        let dispatch = try #require(reply.dispatch, "the function call must be recognised")
        #expect(dispatch.brief == "add a retry to the upload path")
    }

    @Test("an OpenAI response carrying both speech and a function call keeps both")
    func openAIMixedResponseKeepsBoth() throws {
        let body = Data(#"""
        {"output":[
          {"type":"message","content":[{"type":"output_text","text":"Sending that over."}]},
          {"type":"function_call","call_id":"c_1","name":"send_to_session",
           "arguments":"{\"brief\":\"add a retry to the upload path\"}"}]}
        """#.utf8)

        let reply = try VoiceReply.parse(body, wireFormat: .openAIResponses)

        let dispatch = try #require(reply.dispatch, "the spoken half must not swallow the tool call")
        #expect(dispatch.brief == "add a retry to the upload path")
        #expect(reply.text == "Sending that over.", "and the spoken half is still spoken")
    }

    /// Parity with `blankBriefIsRefused` on the Anthropic path. An empty brief must not become an empty turn
    /// injected into a live session, whichever provider produced it.
    @Test("an OpenAI function call with a blank brief is refused rather than sent empty")
    func openAIBlankBriefIsRefused() throws {
        let body = Data(#"""
        {"output":[{"type":"function_call","call_id":"c_1","name":"send_to_session",
          "arguments":"{\"brief\":\"   \"}"}]}
        """#.utf8)

        let reply = try VoiceReply.parse(body, wireFormat: .openAIResponses)

        #expect(reply.dispatch == nil, "an empty brief is not a dispatch")
        #expect(reply.refusalReason != nil, "and the reason has to be reportable")
    }

    // MARK: -: one tool, not two

    /// A board picks its agent when it is created, so the model must not be picking a destination the board
    /// has already picked.
    @Test("the vocabulary is one brief tool plus local control tools")
    func theVocabularyIsOneBriefToolAndDraw() {
        // The two controls at the end reach work that is already running: stop it, or move it to another route.
        #expect(VoiceTool.all.map(\.name) == ["send_to_session",
                                              "cancel_background_task", "reroute_background_task",
                                              "open_browser_tab", "recall", "browser_click", "browser_scroll",
                                              "browser_back", "browser_forward", "browser_navigate"])
        #expect(VoiceTool.all.filter { $0.schema == .brief }.map(\.name) == ["send_to_session"],
                "still exactly one tool that sends a brief anywhere")
    }

    /// The name is load-bearing in the other direction from the description.
    @Test("the one brief tool covers work and finding out, and leaves the asking to Canvas")
    func theOneToolCoversBothAndLeavesTheAskingToCanvas() throws {
        let tool = try #require(VoiceTool.all.first { $0.name == "send_to_session" })
        let text = tool.description.lowercased()

        #expect(text.contains("built") || text.contains("build") || text.contains("changed"),
                "work is what this is for")
        #expect(text.contains("inspect") && text.contains("verify"),
                "and so is finding something out in the project")
        #expect(text.contains("bicycle"), "Bicycle asks, not the model")
        #expect(text.contains("harness"), "the destination comes from the board's saved harness")
        #expect(text.contains("answer the part already established by the conversation"),
                "known context is answered before considering project inspection")
        #expect(text.contains("do not call merely"),
                "the voice model cannot turn a possible improvement into an automatic run")
        #expect(text.contains("explicitly asks"),
                "explicit project work still goes immediately")
        #expect(text.contains("do not announce, promise, or ask permission"),
                "the asking belongs to Canvas")
        #expect(!text.contains("do not call until they say yes"),
                "the model no longer holds a needed dispatch back for a yes")
        #expect(!text.contains("never guess from a stale summary"),
                "the old sentence encouraged needless verification runs")
        #expect(!text.contains("look_up"), "the old tool must not survive as prose")
        #expect(!text.contains("send_to_session"), "nor the other one")
    }

    /// 's restatement is now required on every brief, because after the collapse the model cannot know
    /// whether Canvas will ask: the floor decides that from the brief, after the call has been made.
    @Test("the one brief tool requires a brief, a spoken restatement and an intent")
    func theOneToolRequiresBriefAndUnderstood() throws {
        let tool = try #require(VoiceTool.all.first { $0.name == "send_to_session" })
        let schema = try #require(tool.anthropicJSON["input_schema"] as? [String: Any])
        // `intent` joined them, for the reason the restatement is required: the model is the only party that knows.
        #expect(schema["required"] as? [String] == ["brief", "understood", "intent"])
    }

    /// The model supplies the brief; the board supplies the harness.
    @Test("the board's harness is not a voice-tool parameter")
    func theAgentIsNotAToolParameter() throws {
        let tool = try #require(VoiceTool.all.first { $0.name == "send_to_session" })
        let schema = try #require(tool.anthropicJSON["input_schema"] as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(properties["agent"] == nil)
        #expect((schema["required"] as? [String])?.contains("agent") != true)
    }

    @Test("a send_to_session call parses on the Anthropic wire")
    func sendToSessionParsesOnAnthropic() throws {
        let reply = try VoiceReply.parse(
            Self.anthropicBody("""
            [{"type":"tool_use","id":"tu_1","name":"send_to_session",
              "input":{"brief":"merge PR 22","understood":"You want PR 22 merged."}}]
            """),
            wireFormat: .anthropicMessages
        )

        let dispatch = try #require(reply.dispatch)
        #expect(dispatch.brief == "merge PR 22")
        #expect(dispatch.understood == "You want PR 22 merged.")
    }

    @Test("a send_to_session call parses on the OpenAI wire too")
    func sendToSessionParsesOnOpenAI() throws {
        let body = Data(#"""
        {"output":[{"type":"function_call","call_id":"c_1","name":"send_to_session",
          "arguments":"{\"brief\":\"merge PR 22\",\"understood\":\"You want PR 22 merged.\"}"}]}
        """#.utf8)
        let reply = try VoiceReply.parse(body, wireFormat: .openAIResponses)
        #expect(try #require(reply.dispatch).brief == "merge PR 22")
    }
}
