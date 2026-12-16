import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Compose
@testable import Stage
@testable import CanvasAssembly
@testable import TestSupport

// Step 5: the voice model's `recall` tool and the L2 catalogue in L1.
struct RecallToolTests {

    /// One SSE stream: optional text, then one tool call.
    static func toolStream(text: String, tool: String, json: String) -> String {
        var lines = [
            "event: message_start",
            #"data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","content":[],"model":"x","stop_reason":null,"usage":{"input_tokens":1,"output_tokens":1}}}"#,
            "",
        ]
        var index = 0
        if !text.isEmpty {
            lines += [
                "event: content_block_start",
                #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#, "",
                "event: content_block_delta", HeldSenderLines.textLine(text), "",
                "event: content_block_stop", #"data: {"type":"content_block_stop","index":0}"#, "",
            ]
            index = 1
        }
        let partial = String(decoding: try! JSONSerialization.data(withJSONObject: [
            "type": "content_block_delta", "index": index,
            "delta": ["type": "input_json_delta", "partial_json": json],
        ]), as: UTF8.self)
        lines += [
            "event: content_block_start",
            #"data: {"type":"content_block_start","index":\#(index),"content_block":{"type":"tool_use","id":"toolu_r","name":"\#(tool)","input":{}}}"#,
            "",
            "event: content_block_delta", "data: " + partial, "",
            "event: content_block_stop", #"data: {"type":"content_block_stop","index":\#(index)}"#, "",
            "event: message_delta",
            #"data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}"#, "",
            "event: message_stop", #"data: {"type":"message_stop"}"#, "",
        ]
        return lines.joined(separator: "\n")
    }

    actor RecordingRetriever: BoardRetrieving {
        let passages: [BoardPassage]
        private(set) var recalled: [String] = []
        private(set) var retrieved: [String] = []
        init(_ passages: [BoardPassage]) { self.passages = passages }
        func retrieve(query: String) async throws -> [BoardPassage] { retrieved.append(query); return [] }
        func recall(query: String) async throws -> [BoardPassage] { recalled.append(query); return passages }
    }

    /// The first pass answers in conversation with the context short; the pass after the recall answers
    /// `afterRecall`; a turn with an offer held accepts it.
    actor TwoPassRouter: VoiceTurnRouting {
        let afterRecall: JevAnswers
        private(set) var inputs: [VoiceTurnRoutingInput] = []

        init(afterRecall: JevAnswers) { self.afterRecall = afterRecall }

        /// The pass after a recall: what Jev read with the evidence.
        static func afterRecall(kind: JevAnswers.TurnKind = .respond, coverage: JevAnswers.Coverage,
                                explicit: Double, needsWork: Double = 0.9) -> JevAnswers {
            JevAnswers(requestIntelligible: 0.95, turnKind: .init(kind, confidence: 0.9), needsWork: needsWork,
                       contextCoverage: .init(coverage, confidence: 0.9), explicitBackgroundAction: explicit)
        }

        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            guard moment == .final else { return nil }
            inputs.append(input)
            if input.pendingOffer != nil {
                return JevAnswers(turnKind: .init(.answerToOffer, confidence: 0.9), acceptsPendingOffer: 0.9)
            }
            return input.afterRecall ? afterRecall : JevAnswers(
                requestIntelligible: 0.95, turnKind: .init(.respond, confidence: 0.9), needsWork: 0.1,
                contextCoverage: .init(.insufficient, confidence: 0.9))
        }
    }

    static func rig(sender: any VoiceStreaming, retriever: (any BoardRetrieving)?,
                    router: (any VoiceTurnRouting)? = nil) async -> ScriptedPipeline {
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() }, router: router,
                               retriever: retriever, trace: { _ in })
        return await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
    }

    @Test("recall is in the vocabulary and takes one query")
    func recallIsATool() throws {
        #expect(VoiceTool.all.contains(.recall))
        let schema = try #require(VoiceTool.recall.anthropicJSON["input_schema"] as? [String: Any])
        #expect(schema["required"] as? [String] == ["query"])
        #expect(VoiceTool.recall.description.contains("knowledge base"))
        #expect(VoiceTool.recall.description.lowercased().contains("instead of sending"))
    }

    @Test("a recall call is answered from L2 in one more round trip; the tool never reaches the canvas")
    func recallRoundTrip() async throws {
        let evidence = "The ring buffer holds four seconds of audio."
        let retriever = RecordingRetriever([BoardEvidenceTests.passage(evidence)])
        let sender = ToolMarkupTests.TextsSender([
            Self.toolStream(text: "Let me check my notes.", tool: "recall", json: #"{"query": "ring buffer length"}"#),
            ToolMarkupTests.textStream(["It holds four seconds."]),
        ])
        let rig = await Self.rig(sender: sender, retriever: retriever)

        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "how long is the ring buffer"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        #expect(await retriever.recalled == ["ring buffer length"])
        let requests = sender.requests
        #expect(requests.count == 2, "exactly one more round trip")
        try #require(requests.count == 2)
        let second = try LLMProcessorTests.body(requests[1])
        let system = try BoardEvidenceTests.systemText(requests[1])
        #expect(system.contains(evidence), "the recalled passages reach the second request")
        #expect(system.contains("# FILES IN PLAY"))
        let tools = (second["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(!tools.contains("recall"), "no second recall in the same turn")

        let frames = await rig.frames(at: 1)
        let spoken = frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        // The first pass's unspoken sentence is dropped for the recall, and Canvas says it is looking instead.
        #expect(!spoken.contains("Let me check my notes."))
        #expect(spoken.contains(ReplyProcessor.recallLookupLine))
        #expect(spoken.contains("It holds four seconds."))
        #expect(!frames.compactMap { $0 as? ToolCallFrame }.contains { $0.name == "recall" })
    }

    @Test("a recall with nothing found still answers, and says so to the model")
    func recallFindsNothing() async throws {
        let sender = ToolMarkupTests.TextsSender([
            Self.toolStream(text: "", tool: "recall", json: #"{"query": "the budget"}"#),
            ToolMarkupTests.textStream(["I don't have that in memory."]),
        ])
        let rig = await Self.rig(sender: sender, retriever: RecordingRetriever([]))
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "what was the budget"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()
        #expect(sender.requests.count == 2)
        try #require(sender.requests.count == 2)
        let body = try LLMProcessorTests.body(sender.requests[1])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let last = (messages.last?["content"] as? String) ?? ""
        #expect(last.contains("found nothing"), "the nudge says the recall came back empty: \(last)")
        let spoken = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(spoken.contains("I don't have that in memory."))
    }

    @Test("post-recall Jev sees retrieved evidence and prevents the initial dispatch")
    func recallRechecksCoverage() async throws {
        let evidence = "The ring buffer holds four seconds of audio."
        let router = TwoPassRouter(afterRecall: TwoPassRouter.afterRecall(coverage: .complete, explicit: 0.1))
        let sender = ToolMarkupTests.TextsSender([
            Self.toolStream(text: "Let me check.", tool: "recall", json: #"{"query":"ring buffer length"}"#),
            ToolMarkupTests.textStream(["It holds four seconds."]),
        ])
        let rig = await Self.rig(sender: sender, retriever: RecordingRetriever([
            BoardEvidenceTests.passage(evidence)]), router: router)
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "How long is the ring buffer?"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let inputs = await router.inputs
        #expect(inputs.count == 2)
        #expect(inputs[0].afterRecall == false)
        #expect(!inputs[0].availableContext.contains(evidence))
        #expect(inputs[1].afterRecall)
        #expect(inputs[1].availableContext.contains(evidence))
        let frames = await rig.frames(at: 1)
        #expect(!frames.contains { ($0 as? ToolCallFrame)?.name == VoiceTool.sendToSession.name })
        #expect(frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined().contains("It holds four seconds."))
    }

    @Test("missing recalled evidence is answered: no offer, no dispatch (hand run v7)")
    func recallMissingEvidenceOffers() async throws {
        let router = TwoPassRouter(afterRecall: TwoPassRouter.afterRecall(coverage: .insufficient, explicit: 0.1))
        let sender = ToolMarkupTests.TextsSender([
            Self.toolStream(text: "", tool: "recall", json: #"{"query":"paste flow"}"#),
            ToolMarkupTests.textStream(["I can describe only part of that flow."]),
        ])
        let rig = await Self.rig(sender: sender, retriever: RecordingRetriever([]), router: router)
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "How does paste work?"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let frames = await rig.frames(at: 1)
        #expect(!frames.contains { ($0 as? ToolCallFrame)?.name == VoiceTool.sendToSession.name })
        let spoken = frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(spoken.contains("I can describe only part"))
        #expect(!spoken.contains(Decide.Line.sendAgentOffer))
    }

    @Test("after a recall with partial coverage no offer is held, and a yes sends nothing")
    func recallOfferAcceptance() async throws {
        let router = TwoPassRouter(afterRecall: TwoPassRouter.afterRecall(coverage: .partial, explicit: 0.1))
        let sender = ToolMarkupTests.TextsSender([
            Self.toolStream(text: "", tool: "recall", json: #"{"query":"paste flow"}"#),
            ToolMarkupTests.textStream(["The notes only cover the shortcut."]),
            ToolMarkupTests.textStream(["Okay."]),
        ])
        let rig = await Self.rig(sender: sender, retriever: RecordingRetriever([]), router: router)
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "How does paste work?"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        let spoken = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(!spoken.contains(Decide.Line.sendAgentOffer))

        await rig.pipeline.push(TTSStartedFrame())
        await rig.pipeline.push(TTSStoppedFrame(playedSeconds: 2))
        await rig.pipeline.push(LLMRequestFrame(messages: [ConversationMessage(role: .user, text: "Yes, please.")]))
        #expect(await waitUntil(5) {
            await rig.types(at: 1).filter { $0 == "LLMResponseEndFrame" }.count >= 2
        })
        #expect(await router.inputs.allSatisfy { $0.pendingOffer == nil })
        #expect(!(await rig.frames(at: 1)).contains { ($0 as? ToolCallFrame)?.name == VoiceTool.sendToSession.name })
    }

    @Test("an explicit project action still dispatches after recall")
    func recallExplicitActionDispatches() async throws {
        let router = TwoPassRouter(afterRecall: TwoPassRouter.afterRecall(
            kind: .doWork, coverage: .insufficient, explicit: 0.9))
        let sender = ToolMarkupTests.TextsSender([
            Self.toolStream(text: "", tool: "recall", json: #"{"query":"paste implementation"}"#),
            ToolMarkupTests.textStream(["I'll check the implementation."]),
        ])
        let rig = await Self.rig(sender: sender, retriever: RecordingRetriever([]), router: router)
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "Inspect and fix paste."))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let frames = await rig.frames(at: 1)
        #expect(frames.contains { ($0 as? ToolCallFrame)?.name == VoiceTool.sendToSession.name })
    }

    // MARK: -: a recall turn speaks Canvas's own line

    @Test("a pass ending in recall drops its unspoken sentence; with a sentence already spoken, no lookup line")
    func recallDropsUnspokenPromise() async throws {
        let sender = ToolMarkupTests.TextsSender([
            Self.toolStream(text: "A. So let me send the agent in.", tool: "recall",
                            json: #"{"query": "ring buffer length"}"#),
            ToolMarkupTests.textStream(["It holds four seconds."]),
        ])
        let rig = await Self.rig(sender: sender, retriever: RecordingRetriever([]))

        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "how long is the ring buffer"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let spoken = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta)
        let joined = spoken.joined()
        // The first sentence was complete before the recall was known, and is spoken; the sentence still held
        // when the recall arrived is not.
        #expect(joined.hasPrefix("A."), "\(spoken)")
        #expect(!joined.contains("send the agent"), "\(spoken)")
        // The lookup line is said only while nothing of the reply was spoken; "A." was.
        #expect(!joined.contains(ReplyProcessor.recallLookupLine), "\(spoken)")
        #expect(joined.contains("It holds four seconds."), "\(spoken)")
        // The second request carries only what was spoken as the model's own first words.
        try #require(sender.requests.count == 2)
        let body = try LLMProcessorTests.body(sender.requests[1])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let assistant = messages.filter { $0["role"] as? String == "assistant" }
            .compactMap { $0["content"] as? String }.joined()
        #expect(!assistant.contains("send the agent"), "\(assistant)")
    }

    @Test("a turn without recall reaches speech unchanged and no later than before")
    func noRecallNoDelay() async throws {
        let sender = LLMProcessorTests.HeldSender()
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { BoardEvidenceTests.base() },
                               retriever: RecordingRetriever([]), trace: { _ in })
        let rig = await ScriptedPipeline.make([llm, SpeechChunkerProcessor(), PassThroughProcessor()],
                                              names: ["llm", "chunker", "tail"])
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "how long is the ring buffer"))
        #expect(await waitUntil(5) { sender.openedCount == 1 })

        let deltas = ["Sure. The ring buffer holds", " four seconds of audio. It is sized",
                      " for the echo canceller."]
        sender.yield(#"data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","content":[],"model":"x","stop_reason":null,"usage":{"input_tokens":1,"output_tokens":1}}}"#)
        sender.yield("")
        sender.yield(#"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
        sender.yield("")
        // What a chunker fed straight from the stream would have spoken by now, before the text block ends.
        var direct = SpeechChunker()
        var expected: [String] = []
        for delta in deltas {
            sender.yieldTextDelta(delta)
            expected += direct.accept(delta).map(\.text)
            let now = expected.map { $0.trimmingCharacters(in: .whitespaces) }
            #expect(await waitUntil(5) {
                await rig.frames(at: 2).compactMap { $0 as? TTSTextFrame }
                    .map { $0.chunk.text.trimmingCharacters(in: .whitespaces) } == now
            }, "speech lags the stream after \(delta)")
        }

        sender.yield(#"data: {"type":"content_block_stop","index":0}"#)
        sender.yield("")
        sender.yield(#"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}"#)
        sender.yield("")
        sender.yield(#"data: {"type":"message_stop"}"#)
        sender.yield("")
        expected += direct.flush().map { [$0.text] } ?? []
        let all = expected.map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(await waitUntil(5) {
            await rig.frames(at: 2).compactMap { $0 as? TTSTextFrame }
                .map { $0.chunk.text.trimmingCharacters(in: .whitespaces) } == all
        })
        let text = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(text.trimmingCharacters(in: .whitespaces) == deltas.joined())
        sender.failAllWithCancellation()
    }
}
