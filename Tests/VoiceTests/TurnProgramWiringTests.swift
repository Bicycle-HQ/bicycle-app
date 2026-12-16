import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import CanvasAssembly
@testable import Compose
@testable import KnowledgeBase
@testable import TestSupport

struct TurnProgramWiringTests {

    // MARK: - Rig

    /// Jev's answers for one turn, in the wire shape.
    static func answers(kind: String, named: String = "none", collaborate: Double = 0.05,
                        size: Double = 0, needsWork: Double = 0.1) -> [String: Any] {
        [
            "request_intelligible": ["noul": 0.95],
            "needs_work": ["noul": needsWork],
            "turn_kind": ["choice": kind, "confidence": 0.9],
            "named_place": ["choice": named, "confidence": 0.9],
            "collaborate_on_board": ["noul": collaborate],
            "answer_size": ["score": size, "confidence": 0.8],
        ]
    }

    static func router(_ answers: [String: Any]) throws -> LLMProcessorTests.ImmediateTurnRouter {
        LLMProcessorTests.ImmediateTurnRouter(JevAnswers(answers: answers))
    }

    static func rig(sender: any VoiceStreaming, router: any VoiceTurnRouting,
                    retriever: (any BoardRetrieving)? = nil,
                    board: Decide.BoardState = .empty,
                    context: @escaping @Sendable () -> VoiceContext.Assembled = { BoardEvidenceTests.base() }
    ) async -> ScriptedPipeline {
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: context, router: router,
                               retriever: retriever, boardState: DecideWiringTests.FixedBoard(board: board),
                               trace: { _ in })
        return await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
    }

    static func run(_ utterance: String, rig: ScriptedPipeline) async -> [any Frame] {
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: utterance))
        _ = await waitUntil(5) {
            let types = await rig.types(at: 1)
            return types.contains("LLMResponseEndFrame") || types.contains("OutcomeFrame")
        }
        await rig.settle()
        return await rig.frames(at: 1)
    }

    static func spoken(_ frames: [any Frame]) -> String {
        frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
    }

    static func presentations(_ frames: [any Frame]) -> [PresentationRequest] {
        frames.compactMap { ($0 as? PresentationRequestFrame)?.request }
    }

    static func toolNames(_ request: URLRequest) throws -> [String] {
        let body = try LLMProcessorTests.body(request)
        return (body["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    // MARK: - Replays

    @Test("v57 turn 12: a one-line answer is speech only, with no draw, island or retry")
    func v57Turn12IsSpeechOnly() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([
            "No. Removing the check alone won't do it, because nothing after it reads the image bytes.",
        ])])
        let rig = await Self.rig(sender: sender, router: try Self.router(Self.answers(kind: "respond", size: 0)))
        let frames = await Self.run(
            "If I remove this classifier or the if statement that rules out images, will images be supported?",
            rig: rig)

        #expect(sender.requests.count == 1, "one voice request, no forced retry")
        #expect(Self.spoken(frames).contains("nothing after it reads the image bytes"))
        #expect(!frames.contains { $0 is ToolCallFrame })
        #expect(Self.presentations(frames).isEmpty)
        try #require(sender.requests.count == 1)
        let body = try LLMProcessorTests.body(sender.requests[0])
        #expect(body["tool_choice"] == nil)
        let system = try BoardEvidenceTests.systemText(sender.requests[0])
        #expect(system.contains("- Answer the question itself."), "the plan line is in the prompt")
    }

    /// A voice context laid out the way `VoiceContext.assemble` lays it out: the preamble, then the stable
    /// blocks, then the volatile ones.
    static let stableBlocks = "# WORKING MEMORY\nThe project is a voice board.\n\n"
    static let volatileBlocks = "\n# ON THE CANVAS\n- n1: Mic\n\n# IN FLIGHT\nnothing\n"
    static func turnContext() -> VoiceContext.Assembled {
        let stable = VoiceContext.preamble + stableBlocks
        return VoiceContext.Assembled(prompt: stable + volatileBlocks,
                                      cacheablePrefixLength: stable.count, hasFacts: true)
    }

    @Test("v57 turn 13: an island turn hands the author the whole reply and the voice's context once the text completes")
    func v57Turn13RequestsAnIsland() async throws {
        let first = "Supporting images takes a change in two places."
        let second = "The paste check has to let an image through, and the request has to carry its bytes to the model."
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([first + " ", second])])
        let rig = await Self.rig(sender: sender, router: try Self.router(Self.answers(kind: "respond", size: 3)),
                                 context: { TurnProgramWiringTests.turnContext() })
        let utterance = "what do we need to do to support images?"
        let frames = await Self.run(utterance, rig: rig)

        let shown = Self.presentations(frames)
        #expect(shown.count == 1)
        #expect(shown.first?.place == .island)
        #expect(shown.first?.question == utterance)
        #expect(shown.first?.spokenReply == first + " " + second, "the whole reply, not the first sentence")
        let request = frames.firstIndex { $0 is PresentationRequestFrame }
        let secondText = frames.lastIndex { ($0 as? LLMTextFrame)?.delta.contains("bytes to the model") == true }
        #expect(request != nil && secondText != nil)
        if let request, let secondText {
            #expect(secondText < request, "pushed after the text stream completes")
        }
        let context = try #require(shown.first?.voiceContext)
        #expect(context.contains("# WORKING MEMORY\nThe project is a voice board."))
        #expect(context.contains("# ON THE CANVAS\n- n1: Mic"))
        #expect(context.contains("# IN FLIGHT"))
        #expect(!context.contains("You are the voice of Bicycle"), "no preamble")
        #expect(!context.contains(ReplyProcessor.instructionsHeader), "no turn-plan line")
        #expect(shown.first?.conversation == [ConversationMessage(role: .user, text: utterance)])
        #expect(!frames.contains { $0 is ToolCallFrame })
        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        #expect(system.contains(ReplyProcessor.islandPlanLines(first: ReplyProcessor.firstSentenceLine)))
    }

    @Test("an island turn that recalled hands the author what recall found")
    func islandTurnCarriesRecall() async throws {
        let found = "The paste classifier refuses images before the turn is built."
        let retriever = RecallToolTests.RecordingRetriever([BoardEvidenceTests.passage(found)])
        let sender = ToolMarkupTests.TextsSender([
            RecallToolTests.toolStream(text: "", tool: "recall", json: #"{"query": "image paste"}"#),
            ToolMarkupTests.textStream(["Two places change: the classifier and the request."]),
        ])
        let rig = await Self.rig(sender: sender, router: try Self.router(Self.answers(kind: "respond", size: 3)),
                                 retriever: retriever, context: { TurnProgramWiringTests.turnContext() })
        let frames = await Self.run("what changes for image paste?", rig: rig)

        let shown = Self.presentations(frames)
        #expect(shown.map(\.place) == [.island])
        #expect(shown.first?.spokenReply.contains("Two places change") == true)
        #expect(shown.first?.voiceContext.contains(found) == true, "recall's passages reach the author")
        #expect(shown.first?.voiceContext.contains(ReplyProcessor.instructionsHeader) == false)
    }

    @Test("v57 turn 8: \"draw the flowchart on the whiteboard\" goes to the whiteboard")
    func v57Turn8GoesToTheWhiteboard() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([
            "It shows a paste coming in and hitting the image check. Text goes on to become a voice turn.",
        ])])
        let rig = await Self.rig(sender: sender, router: try Self.router(
            Self.answers(kind: "respond", named: "whiteboard", size: 2)))
        let frames = await Self.run("draw the flowchart on the whiteboard", rig: rig)

        #expect(Self.presentations(frames).map(\.place) == [.whiteboardNamed])
        #expect(!frames.contains { $0 is ToolCallFrame }, "the voice does not draw")
        #expect(!Self.spoken(frames).isEmpty)
    }

    // MARK: - The other branches

    @Test("noise: nothing is said and the voice model is not called")
    func noiseIsSilent() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["Sure."])])
        let rig = await Self.rig(sender: sender, router: try Self.router(Self.answers(kind: "noise")))
        let frames = await Self.run("mm-hm", rig: rig)

        #expect(sender.requests.isEmpty)
        #expect(Self.spoken(frames).isEmpty)
        #expect(frames.compactMap { $0 as? OutcomeFrame }.first?.outcome.abandonedReason == .judgedNotARequest)
    }

    @Test("work: \"stop that task\" cancels the most recent task with no voice call and leaves the receipt to the app")
    func controlSpeaksTheReceipt() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["I'll stop it."])])
        var answers = Self.answers(kind: "do_work")
        answers["open_task"] = ["choice": "running", "confidence": 0.9]
        answers["task_action"] = ["choice": "stop", "confidence": 0.96]
        let rig = await Self.rig(sender: sender, router: try Self.router(answers), board: DecideWiringTests.running,
                                 context: {
            var context = TurnProgramWiringTests.turnContext()
            context.inFlightText = "- Opus: fix the paste guard (running 2m)"
            return context
        })
        let frames = await Self.run("stop that task", rig: rig)

        #expect(sender.requests.isEmpty, "the voice model is not called")
        let calls = frames.compactMap { $0 as? ToolCallFrame }
        #expect(calls.map(\.name) == [VoiceTool.cancelBackgroundTask.name])
        #expect(calls.first?.input["task"] == "", "an empty target is grounded to the most recent run by the app")
        #expect(Self.spoken(frames).isEmpty, "the app's receipt names the task; Canvas says nothing here")
    }

    // MARK: - Spoken shape

    @Test("a promise sentence is stripped before speech")
    func promiseSentenceIsStripped() {
        var stream = SpokenShapeStream()
        var said = stream.feed("I'll check the code. ")
        said += stream.feed("The check is at line 108.")
        said += stream.finish()
        #expect(said.trimmingCharacters(in: .whitespaces) == "The check is at line 108.")
    }

    // MARK: - Tools

    @Test("the respond voice is offered recall only, and Canvas says it is looking once")
    func respondOffersRecallOnly() async throws {
        let retriever = RecallToolTests.RecordingRetriever([])
        let sender = ToolMarkupTests.TextsSender([
            RecallToolTests.toolStream(text: "", tool: "recall", json: #"{"query": "paste flow"}"#),
            ToolMarkupTests.textStream(["The notes don't cover it."]),
        ])
        let rig = await Self.rig(sender: sender, router: try Self.router(Self.answers(kind: "respond")),
                                 retriever: retriever)
        let frames = await Self.run("how does paste work?", rig: rig)

        try #require(sender.requests.count == 2)
        #expect(try Self.toolNames(sender.requests[0]) == [VoiceTool.recall.name])
        #expect(try Self.toolNames(sender.requests[1]).isEmpty, "no second recall")
        let spoken = Self.spoken(frames)
        #expect(spoken.components(separatedBy: ReplyProcessor.recallLookupLine).count == 2,
                "the lookup line is said exactly once: \(spoken)")
        #expect(spoken.contains("The notes don't cover it."))
    }
}
