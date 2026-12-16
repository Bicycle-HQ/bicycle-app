import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Compose
@testable import CanvasAssembly
@testable import Decide
@testable import TestSupport
@testable import VoiceTurn

/// Task 8: pins what the voice turn node did as one `LLMProcessor`, and checks the split into
/// `DecideProcessor` and `ReplyProcessor` inside `VoiceTurnNode` keeps it.
struct DecideReplySplitTests {

    // MARK: - Rig

    /// The node or nodes that answer a turn, head first, with their names.
    static func turnNodes(sender: any VoiceStreaming, router: (any VoiceTurnRouting)? = nil)
        -> (nodes: [any FrameProcessor], names: [String]) {
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { LLMProcessorTests.context() }, router: router)
        return ([llm], ["llm"])
    }

    /// The turn nodes, then `tail`.
    static func rig(sender: any VoiceStreaming, router: (any VoiceTurnRouting)? = nil,
                    tail: any FrameProcessor = PassThroughProcessor()) async -> (ScriptedPipeline, Int) {
        let built = turnNodes(sender: sender, router: router)
        let rig = await ScriptedPipeline.make(built.nodes + [tail], names: built.names + ["tail"])
        return (rig, built.nodes.count)
    }

    static let turnID = UUID(uuidString: "00000000-0000-0000-0000-00000000A001")!

    static func request(_ text: String, id: UUID = turnID) -> LLMRequestFrame {
        LLMRequestFrame(messages: [ConversationMessage(role: .user, text: text)], userUtterance: text, operationID: id)
    }

    /// A frame as the sequence test compares it: its type and its text.
    static func describe(_ frame: any Frame) -> String {
        switch frame {
        case let text as LLMTextFrame: "LLMTextFrame(\(text.delta))"
        case let plan as TurnPlanFrame:
            "TurnPlanFrame(\(plan.plan.traceLine) turn=\(plan.turnID.map { "\($0)" } ?? "-") held=\(plan.held))"
        case let end as LLMResponseEndFrame: "LLMResponseEndFrame(\(end.stopReason ?? "nil"))"
        case let start as LLMResponseStartFrame: "LLMResponseStartFrame(\(start.turnID.map { "\($0)" } ?? "-"))"
        case let first as ReplyFirstTokenFrame: "ReplyFirstTokenFrame(\(first.turnID))"
        case let cues as CueTableFrame: "CueTableFrame(\(cues.table == nil ? "none" : "table"))"
        case let partial as InterimTranscriptionFrame: "InterimTranscriptionFrame(\(partial.text))"
        default: String(describing: type(of: frame))
        }
    }

    /// The tail's frames, `StartFrame` left out.
    static func tailSequence(_ rig: ScriptedPipeline, tail: Int) async -> [String] {
        await rig.frames(at: tail).filter { !($0 is StartFrame) }.map(describe)
    }

    /// Keeps the push of the first reply it sees, so a test can send speaker frames upstream while that reply
    /// is still streaming.
    actor UpstreamSpeaker: FrameProcessor {
        private var push: Push?
        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            if frame is LLMResponseStartFrame, self.push == nil { self.push = push }
            return .pass
        }
        var ready: Bool { push != nil }
        func sendUp(_ frame: any Frame) async { await push?(frame, .upstream) }
    }

    /// One whole text block on every open stream, then the streams end.
    static func answer(_ sender: LLMProcessorTests.HeldSender, _ text: String) {
        sender.yield("event: content_block_start")
        sender.yield(#"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
        sender.yield("")
        sender.yieldTextDelta(text)
        sender.yield("event: content_block_stop")
        sender.yield(#"data: {"type":"content_block_stop","index":0}"#)
        sender.yield("")
        sender.finishAll()
    }

    // MARK: - The frame sequence

    @Test("a recorded request emits the pinned frame sequence: types and text")
    func recordedRequestFrameSequence() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["The pipeline is ", "a chain of nodes."])])
        let (rig, tail) = await Self.rig(sender: sender)
        await rig.pipeline.push(Self.request("What does this project do?"))
        #expect(await waitUntil(5) { await rig.types(at: tail).contains("LLMResponseEndFrame") })
        await rig.settle()
        let turn = Self.turnID
        let expected = [
            "TurnPlanFrame(turnplan version=1 source=default_voice_only intent=answer placement=none budget=full "
                + "actor=person:person pieces=voice actions=none offer=none walk=none grounding=uncovered "
                + "turn=\(turn) held=false)",
            "CueTableFrame(none)",
            "LLMResponseStartFrame(\(turn))",
            "ReplyFirstTokenFrame(\(turn))",
            "LLMTextFrame(The pipeline is a chain of nodes. )",
            "LLMTextBlockEndFrame",
            "LLMResponseEndFrame(end_turn)",
        ]
        let actual = await Self.tailSequence(rig, tail: tail)
        #expect(actual == expected, "\(actual)")
    }

    // MARK: - Today's blocking

    @Test("a partial pushed while the reply streams is handled only after the reply ends; past 64 queued, droppable frames drop")
    func partialWaitsForTheReply() async throws {
        let sender = LLMProcessorTests.HeldSender()
        let (rig, tail) = await Self.rig(sender: sender)
        await rig.pipeline.push(Self.request("What does this project do?"))
        #expect(await waitUntil(5) { sender.openedCount == 1 })
        sender.yield("event: content_block_start")
        sender.yield(#"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
        sender.yield("")
        sender.yieldTextDelta("The pipeline is a chain. ")

        // Mid-reply: seventy VAD frames, then a partial of the next turn.
        for _ in 0..<70 { await rig.pipeline.push(VoiceActivityFrame(probability: 0.1, isAboveThreshold: false)) }
        await rig.pipeline.push(InterimTranscriptionFrame(text: "and the next", operationID: UUID()))
        try await Task.sleep(nanoseconds: 200_000_000)
        // The turn node has not handled it, and nothing of it went on.
        #expect(!(await rig.types(at: 0).contains("InterimTranscriptionFrame")))
        #expect(!(await rig.types(at: tail).contains("InterimTranscriptionFrame")))
        #expect(!(await rig.types(at: tail).contains("LLMResponseEndFrame")))

        sender.yield("event: content_block_stop")
        sender.yield(#"data: {"type":"content_block_stop","index":0}"#)
        sender.yield("")
        sender.finishAll()
        #expect(await waitUntil(5) { await rig.types(at: tail).contains("InterimTranscriptionFrame") })
        await rig.settle()

        // The turn node saw the partial after the request, with seven of the seventy VAD frames dropped at
        // its door (more than 64 behind them).
        let first = await rig.types(at: 0).filter { $0 != "StartFrame" }
        #expect(first.first == "LLMRequestFrame")
        #expect(first.filter { $0 == "VoiceActivityFrame" }.count == 63)
        #expect(first.last == "InterimTranscriptionFrame")
        // Downstream, the reply ended before the partial passed.
        let types = await rig.types(at: tail)
        let end = try #require(types.firstIndex(of: "LLMResponseEndFrame"))
        let partial = try #require(types.firstIndex(of: "InterimTranscriptionFrame"))
        #expect(end < partial)
    }

    // MARK: - One order for both directions

    /// The speaker's frames come upstream, the person's downstream.
    @Test("frames from both directions that wait out a reply are handled in arrival order")
    func bothDirectionsKeepOneOrder() async throws {
        let sender = LLMProcessorTests.HeldSender()
        let router = TurnPathRound2Tests.MomentRouter(turns: [nil, nil])
        let speaker = UpstreamSpeaker()
        let (rig, tail) = await Self.rig(sender: sender, router: router, tail: speaker)
        await rig.pipeline.push(Self.request("What does this project do?"))
        #expect(await waitUntil(5) { await speaker.ready })

        await speaker.sendUp(TTSStartedFrame())
        await rig.pipeline.push(UserStartedSpeakingFrame())
        await speaker.sendUp(TTSStoppedFrame())
        Self.answer(sender, "It is a voice canvas. ")
        #expect(await waitUntil(5) { await rig.types(at: tail).contains("LLMResponseEndFrame") })
        await rig.settle()

        let second = UUID()
        await rig.pipeline.push(Self.request("And the next part?", id: second))
        #expect(await waitUntil(5) { await router.turnInputs.count == 2 })
        #expect(await waitUntil(5) { sender.openedCount == 2 })
        Self.answer(sender, "The next part is speech. ")
        let inputs = await router.turnInputs
        try #require(inputs.count == 2)
        #expect(inputs[0].board?.speaking == false)
        #expect(inputs[1].board?.speaking == true,
                "Canvas was speaking when the person began this turn")
    }

    // MARK: - Interruption and the hand-back

    @Test("a barge-in while Reply's stream runs cancels the reply; Decide then handles the next turn's frames")
    func bargeInCancelsReplyAndReleasesDecide() async throws {
        let sender = LLMProcessorTests.HeldSender()
        let (rig, tail) = await Self.rig(sender: sender)
        await rig.pipeline.push(Self.request("What does this project do?"))
        #expect(await waitUntil(5) { sender.openedCount == 1 })
        sender.yield("event: content_block_start")
        sender.yield(#"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
        sender.yield("")
        sender.yieldTextDelta("The pipeline is a chain. ")
        sender.yieldTextDelta("It has nodes. ")
        #expect(await waitUntil(5) { await rig.types(at: tail).contains("LLMTextFrame") })

        await rig.pipeline.interrupt(reason: .bargeIn)
        #expect(await waitUntil(2) { await rig.head.interruptions == 1 })
        let textsAtBargeIn = await rig.types(at: tail).filter { $0 == "LLMTextFrame" }.count
        // What a real cancelled transport does, then more text that must not be spoken.
        sender.yieldTextDelta("This must not be heard. ")
        sender.failAllWithCancellation()
        await rig.settle()
        let types = await rig.types(at: tail)
        #expect(types.filter { $0 == "LLMTextFrame" }.count == textsAtBargeIn)
        #expect(!types.contains("LLMResponseEndFrame"), "a cancelled reply pushes nothing further")
        #expect(!(await Self.tailSequence(rig, tail: tail)).contains("LLMTextFrame(This must not be heard. )"))

        // The next turn's first frame is handled, and its reply runs.
        let next = UUID()
        await rig.pipeline.push(InterimTranscriptionFrame(text: "and then", operationID: next))
        #expect(await waitUntil(5) { await rig.types(at: 0).contains("InterimTranscriptionFrame") })
        await rig.pipeline.push(Self.request("And then?", id: next))
        #expect(await waitUntil(5) { sender.openedCount == 2 })
        Self.answer(sender, "Then the speaker. ")
        #expect(await waitUntil(5) { await rig.types(at: tail).contains("LLMResponseEndFrame") })
    }

    @Test("a reply that ends by cancellation still hands a finished value back to Decide")
    func cancelledReplyStillFinishes() async throws {
        let sender = LLMProcessorTests.HeldSender()
        let decide = DecideProcessor(context: { LLMProcessorTests.context() })
        let reply = ReplyProcessor(sender: sender, credential: LLMProcessorTests.credential(),
                                   context: { LLMProcessorTests.context() }, planner: Decide.plan)
        let push = Push { _, _ in }
        let turn = try #require(await decide.decideTurn(Self.request("What does this project do?"), push: push))
        let queries = DecideQueries(currentTurnID: { await decide.currentTurn() },
                                    recalledFiles: { await decide.recalledFiles($0) })
        let running = Task { await reply.run(turn, queries: queries, push: push) }
        #expect(await waitUntil(5) { sender.openedCount == 1 })
        running.cancel()
        sender.failAllWithCancellation()
        let finished = await finishes(within: 5) { _ = await running.value }
        #expect(finished, "the cancelled reply returned")
        let done = await running.value
        #expect(done.end == nil, "a cancelled reply does not reach the turn's end")
        await decide.finish(done)
        #expect(await decide.currentTurn() == Self.turnID)
    }

    // MARK: - The hand-back belongs to its own turn

    /// Blocks its first `stage` until released, and ignores cancellation, as a main-actor view move does.
    actor BlockingStaging: PlanStaging {
        private var waiter: CheckedContinuation<Void, Never>?
        private var blocked = false
        private(set) var isWaiting = false
        func stage(_ plan: Decide.TurnPlan) async -> [Decide.Action] {
            if !blocked {
                blocked = true
                await withCheckedContinuation { waiter = $0; isWaiting = true }
            }
            return plan.actions.filter { if case .show = $0 { true } else { false } }
        }
        func release() { waiter?.resume(); waiter = nil; isWaiting = false }
    }

    /// Every frame one call pushed.
    actor FrameLog {
        private(set) var frames: [any Frame] = []
        func add(_ frame: any Frame) { frames.append(frame) }
        var types: [String] { frames.map { String(describing: type(of: $0)) } }
        var push: Push { Push { [self] frame, _ in await self.add(frame) } }
    }

    /// Turn A is cut by a barge-in while its view move is still running (the move ignores cancellation).
    @Test("a cancelled turn that resumes during the next turn does not touch the next turn's hand-back")
    func resumedTurnLeavesTheNextTurnAlone() async throws {
        let router = DecideWiringTests.JevRouter([
            DecideWiringTests.answers(.show, target: "P3", size: 3),
            DecideWiringTests.answers(.doWork, needsWork: 0.9, taskSpecified: 0.9),
        ])
        let staging = BlockingStaging()
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["That's the flow diagram."])])
        let decide = DecideProcessor(context: { TurnProgramWiringTests.turnContext() }, router: router,
                                     boardState: DecideWiringTests.FixedBoard(board: DecideWiringTests.diagramBoard))
        let reply = ReplyProcessor(sender: sender, credential: LLMProcessorTests.credential(),
                                   context: { TurnProgramWiringTests.turnContext() }, router: router,
                                   planner: Decide.plan,
                                   boardState: DecideWiringTests.FixedBoard(board: DecideWiringTests.diagramBoard),
                                   staging: staging, lateWait: .seconds(5))
        let handed = HandBack()
        let queries = DecideQueries(currentTurnID: { await decide.currentTurn() },
                                    recalledFiles: { await decide.recalledFiles($0) },
                                    finish: { done in await handed.add(done); await decide.finish(done) })

        let logA = FrameLog(), logB = FrameLog()
        let pushA = await logA.push, pushB = await logB.push
        let turnA = try #require(await decide.decideTurn(Self.request("show me the diagram"), push: pushA))
        let runningA = Task { await reply.run(turnA, queries: queries, push: pushA) }
        #expect(await waitUntil(5) { await staging.isWaiting })
        runningA.cancel()   // the barge-in cancels A's consumer task

        let idB = UUID()
        let decidedB = try #require(await decide.decideTurn(
            Self.request("look into why the paste guard drops images", id: idB), push: pushB))
        let (gate, open) = AsyncStream<Void>.makeStream()
        let plan = decidedB.plan
        let late = Task<Decide.TurnPlan, Never> { for await _ in gate { break }; return plan }
        let turnB = DecidedTurn(plan: plan, late: late, context: decidedB.context, recorded: decidedB.recorded,
                                lastVersion: decidedB.lastVersion)
        let runningB = Task { await reply.run(turnB, queries: queries, push: pushB) }
        #expect(await waitUntil(5) { await logB.types.contains("ToolCallFrame") })

        await staging.release()
        let doneA = await runningA.value
        open.yield(())
        let doneB = await runningB.value

        let typesB = await logB.types
        #expect(typesB.contains("LLMResponseEndFrame"), "B ends: \(typesB)")
        // B's turn end is B's, handed back before its `LLMResponseEndFrame` or on return; A, cut before its
        // end, hands back no end at all.
        let ends = (await handed.values + [doneA, doneB]).compactMap(\.end?.utterance)
        #expect(ends == ["look into why the paste guard drops images"], "\(ends)")
    }

    /// Every hand-back a call made through `DecideQueries.finish`.
    actor HandBack {
        private(set) var values: [TurnFinished] = []
        func add(_ done: TurnFinished) { values.append(done) }
    }

    // MARK: - The barge-in count across the two hops

    static func heldOffer(epoch: Int) -> HeldOffer {
        HeldOffer(offer: Decide.Offer(asked: "Want me to send an agent to look into that?",
                                      kind: .sendAgent(brief: "the paste guard")),
                  turn: turnID, heldAt: Date(), playback: .pending, epoch: epoch)
    }

    /// `VoiceTurnNode.interrupted` counts the barge-in in Reply, then in Decide.
    @Test("an offer installed between the two interrupt hops is cut only if it was held before the barge-in")
    func offerBetweenInterruptHops() async throws {
        // Held before the barge-in (Reply's count was 0), applied between the hops: Decide's own hop cuts it.
        let before = DecideProcessor(context: { LLMProcessorTests.context() })
        let replyBefore = ReplyProcessor(sender: LLMProcessorTests.HeldSender(),
                                         credential: LLMProcessorTests.credential(),
                                         context: { LLMProcessorTests.context() }, planner: Decide.plan)
        await replyBefore.interrupted()
        await before.finish(TurnFinished(offer: .hold(Self.heldOffer(epoch: 0))))
        await before.interrupted()
        #expect(await before.heldOfferPlaybackForTests == .cut)

        // Held after Reply counted the barge-in (epoch 1), applied between the hops: Decide's hop leaves it.
        let after = DecideProcessor(context: { LLMProcessorTests.context() })
        await after.finish(TurnFinished(offer: .hold(Self.heldOffer(epoch: 1))))
        await after.interrupted()
        #expect(await after.heldOfferPlaybackForTests == .pending)

        // Held before the barge-in, applied after both hops: `finish` cuts it.
        let late = DecideProcessor(context: { LLMProcessorTests.context() })
        await late.interrupted()
        await late.finish(TurnFinished(offer: .hold(Self.heldOffer(epoch: 0))))
        #expect(await late.heldOfferPlaybackForTests == .cut)
    }
}
