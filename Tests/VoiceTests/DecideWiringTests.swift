import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import TestSupport

/// B2: LLMProcessor decides every turn with `Decide.plan` and runs the plan as it stands: staging for view
/// and walk actions, the voice model within the plan's budget, presentations with the plan's placement, and
/// the plan's work actions as tool calls.
@Suite("Decide wiring: one plan per turn, run as it stands")
struct DecideWiringTests {

    // MARK: - Doubles

    /// Records every plan it is handed and runs its view moves.
    actor FakeStaging: PlanStaging {
        private(set) var plans: [Decide.TurnPlan] = []
        func stage(_ plan: Decide.TurnPlan) async -> [Decide.Action] {
            plans.append(plan)
            return plan.actions.filter { if case .show = $0 { true } else { false } }
        }
    }

    /// A real open task on the board, keyed as `open_task` lists it.
    static let running = Decide.BoardState(openTasks: [
        .init(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!, key: "running",
              brief: "fix the paste guard"),
    ])

    struct FixedBoard: BoardStateProvider {
        let board: Decide.BoardState
        func boardState() async -> Decide.BoardState { board }
    }

    /// Answers the final call with the next answers in its queue, after the test releases it when `held`.
    actor JevRouter: VoiceTurnRouting {
        private var queue: [JevAnswers?]
        private let held: Bool
        private var delays: [Duration]
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var finalInputs: [VoiceTurnRoutingInput] = []

        /// - Parameter delays: how long each final call takes, in order.
        init(_ queue: [JevAnswers?], held: Bool = false, delays: [Duration] = []) {
            self.queue = queue
            self.held = held
            self.delays = delays
        }

        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            guard moment == .final else { return nil }
            finalInputs.append(input)
            let answers = queue.isEmpty ? nil : queue.removeFirst()
            let delay = delays.isEmpty ? Duration.zero : delays.removeFirst()
            if held, !released { await withCheckedContinuation { waiter = $0 } }
            if delay > .zero { try? await Task.sleep(for: delay) }
            return answers
        }

        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }

        var wasReleased: Bool { released }
    }

    // MARK: - Rig

    static let flow = Address(surface: "I1", part: "flow")
    static let diagramBoard = Decide.BoardState(
        islandInView: "I1", subjectIsland: "I1",
        places: [.init(key: "P3", address: flow, label: "the diagram", kind: .block)])

    static func answers(_ kind: JevAnswers.TurnKind, needsWork: Double = 0.1, target: String? = nil,
                        place: JevAnswers.NamedPlace? = nil, size: Double? = nil, taskSpecified: Double? = nil,
                        coverage: JevAnswers.Coverage? = nil, accepts: Double? = nil,
                        openTask: String? = nil, taskAction: JevAnswers.TaskAction? = nil) -> JevAnswers {
        JevAnswers(requestIntelligible: 0.95, turnKind: .init(kind, confidence: 0.9),
                   openTask: openTask.map { .init($0, confidence: 0.9) },
                   taskAction: taskAction.map { .init($0, confidence: 0.9) },
                   taskSpecified: taskSpecified, needsWork: needsWork,
                   target: target.map { .init($0, confidence: 0.9) },
                   namedPlace: place.map { .init($0, confidence: 0.9) },
                   answerSize: size.map { .init(score: $0, confidence: 0.9) },
                   acceptsPendingOffer: accepts,
                   contextCoverage: coverage.map { .init($0, confidence: 0.9) })
    }

    struct Rig {
        let pipeline: ScriptedPipeline
        let llm: VoiceTurnNode
        let trace: TraceLog
    }

    static func rig(sender: any VoiceStreaming, router: any VoiceTurnRouting,
                    board: Decide.BoardState = .empty, staging: any PlanStaging = NoPlanStaging(),
                    inFlight: String? = nil, sheet: Bool = false, typed: Bool = false,
                    lateWait: Duration = ReplyProcessor.defaultLateWait,
                    lateMaxAge: Duration = ReplyProcessor.defaultLateMaxAge) async -> Rig {
        let trace = TraceLog()
        let scope = ConversationScope.board(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!,
                                            sessionID: "s")
        let llm = VoiceTurnNode(
            sender: sender, credential: LLMProcessorTests.credential(),
            context: {
                var context = TurnProgramWiringTests.turnContext()
                context.inFlightText = inFlight
                return context
            },
            router: router, conversationScope: scope, dispatchSheetScope: { sheet ? scope : nil },
            boardState: FixedBoard(board: board), staging: staging, typed: typed,
            lateWait: lateWait, lateMaxAge: lateMaxAge, trace: { trace.accept($0) })
        let pipeline = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
        return Rig(pipeline: pipeline, llm: llm, trace: trace)
    }

    /// The speaker reports `line`'s first audio and, when `line` is the held offer's, the playback record of
    /// the chunk that said it, at the offer's place in its reply: complete unless `record` says otherwise, or
    /// none for `nil`.
    static func played(_ line: String, _ rig: Rig, ends: Bool = true,
                       record: UtterancePlayback.Outcome? = .complete) async {
        await rig.pipeline.push(TTSStartedFrame())
        await rig.pipeline.push(SpeechStartedFrame(text: line))
        if let record { await Self.record(line, rig, outcome: record) }
        if ends { await rig.pipeline.push(TTSStoppedFrame(playedSeconds: 2)) }
        await rig.pipeline.settle()
    }

    /// The speaker's playback record of the held offer's line, when `line` is it: complete, or cut halfway
    /// through its frames.
    static func record(_ line: String, _ rig: Rig, outcome: UtterancePlayback.Outcome) async {
        guard let asked = await rig.llm.heldOfferForTests?.asked,
              Decide.normalised(line).hasSuffix(Decide.normalised(asked)),
              let span = await rig.llm.heldOfferSpanForTests else { return }
        let playback = UtterancePlayback(tag: UtteranceTag(id: 1, owner: nil, text: line), outcome: outcome,
                                         framesGenerated: 10, framesPlayed: outcome == .complete ? 10 : 5)
        let position = SpokenPosition(turn: nil, reply: span.reply, start: span.start, length: span.end - span.start)
        await rig.pipeline.push(UtterancePlayedFrame(playback: playback, position: position))
        await rig.pipeline.settle()
    }

    static func ends(_ rig: Rig) async -> Int {
        await rig.pipeline.types(at: 1).filter { $0 == "LLMResponseEndFrame" || $0 == "OutcomeFrame" }.count
    }

    /// Pushes one request and returns the frames it produced at the tail. - Parameter heard: Canvas lines
    /// that played to their end before this turn: the speaker's start and stop for each reach the processor
    /// first, and the history holds them as `SpokenReplyHistory` writes them.
    static func turn(_ utterance: String, _ rig: Rig, timeout: Double = 6, heard: [String] = []) async -> [any Frame] {
        for line in heard { await Self.played(line, rig) }
        let before = await rig.pipeline.frames(at: 1).count
        let ended = await Self.ends(rig)
        let notes = heard.map { ConversationMessage(role: .context, text: ConversationMessage.canvasLinePrefix + $0) }
        await rig.pipeline.push(LLMRequestFrame(messages: notes + [ConversationMessage(role: .user, text: utterance)],
                                                userUtterance: utterance))
        _ = await waitUntil(timeout) { await Self.ends(rig) > ended }
        await rig.pipeline.settle()
        return Array(await rig.pipeline.frames(at: 1).dropFirst(before))
    }

    static func spoken(_ frames: [any Frame]) -> String {
        frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
    }

    static func calls(_ frames: [any Frame]) -> [ToolCallFrame] { frames.compactMap { $0 as? ToolCallFrame } }

    static func plans(_ frames: [any Frame]) -> [Decide.TurnPlan] {
        frames.compactMap { ($0 as? TurnPlanFrame)?.plan }
    }

    static func sender(_ text: String) -> ToolMarkupTests.TextsSender {
        ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([text])])
    }

    // MARK: - (a)–(i)

    @Test("(b) draw the onboarding flow with needs_work 0.10 goes to the whiteboard and dispatches nothing")
    func lowNeedsWorkDrawsOnTheWhiteboard() async throws {
        let sender = Self.sender("It starts at sign-up and ends at the first board.")
        let router = JevRouter([Self.answers(.doWork, needsWork: 0.10, place: .whiteboard)])
        let rig = await Self.rig(sender: sender, router: router)
        let frames = await Self.turn("draw the onboarding flow", rig)

        let shown = frames.compactMap { ($0 as? PresentationRequestFrame)?.request }
        #expect(shown.map(\.place) == [.whiteboardNamed])
        #expect(Self.calls(frames).isEmpty)
    }

    @Test("(f) every turn emits one TurnPlanFrame per version and one turnplan trace line each")
    func onePlanFramePerVersion() async throws {
        let sender = Self.sender("Images need two changes.")
        let immediate = JevRouter([Self.answers(.respond, size: 0)])
        let plain = await Self.rig(sender: sender, router: immediate)
        let frames = await Self.turn("how does paste work?", plain)
        #expect(Self.plans(frames).map(\.version) == [1])
        #expect(plain.trace.lines.filter { $0.hasPrefix("turnplan version=1 ") }.count == 1)
    }

    @Test("(g) one ReplyFirstTokenFrame goes out before the first LLMTextFrame")
    func firstTokenFrameOnce() async throws {
        let rig = await Self.rig(sender: Self.sender("It copies the rows."),
                                 router: JevRouter([Self.answers(.respond)]))
        let frames = await Self.turn("what does it do?", rig)
        let tokens = frames.indices.filter { frames[$0] is ReplyFirstTokenFrame }
        let firstText = try #require(frames.firstIndex { $0 is LLMTextFrame })
        #expect(tokens.count == 1)
        #expect(tokens.first.map { $0 < firstText } == true)
    }

    @Test("(h) grounding uncovered: the prompt forbids invented specifics; covered: no such rule")
    func groundingRule() async throws {
        let rule = "Only specific names, paths, numbers or quotes that are not in your context are off limits"
        for (coverage, present) in [(JevAnswers.Coverage.insufficient, true), (.complete, false)] {
            let sender = Self.sender("I don't know that yet.")
            let rig = await Self.rig(sender: sender, router: JevRouter([Self.answers(.respond, coverage: coverage)]))
            _ = await Self.turn("which files did PR 43 change?", rig)
            let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
            #expect(system.contains(rule) == present, "coverage=\(coverage)")
        }
    }

    // MARK: - Ported legacy behaviour

    @Test("a bare yes with nothing held, running or waiting is answered by the voice, never sent")
    func bareYesIsAnswered() async throws {
        let sender = Self.sender("Great, glad that helps.")
        let rig = await Self.rig(sender: sender, router: JevRouter([Self.answers(.doWork, needsWork: 0.9,
                                                                                  taskSpecified: 0.9)]))
        let frames = await Self.turn("yes", rig)
        #expect(Self.calls(frames).isEmpty)
        #expect(sender.requests.count == 1)
    }

    @Test("unintelligible words are read back and nothing is sent")
    func unintelligibleIsReadBack() async throws {
        var answers = Self.answers(.doWork, needsWork: 0.9, taskSpecified: 0.9)
        answers.requestIntelligible = 0.1
        let sender = Self.sender("Unused.")
        let rig = await Self.rig(sender: sender, router: JevRouter([answers]))
        let frames = await Self.turn("council d crowd tax and the weather tomorrow", rig)
        #expect(Self.calls(frames).isEmpty)
        #expect(Self.spoken(frames) == Decide.Line.unintelligible("council d crowd tax and the weather tomorrow"))
        #expect(sender.requests.isEmpty)
    }

    // 2fe52f1c: Jev's reading routes a video request; the notice still reads the words (TaskEvent.isVideoRequest).

    @Test("a cancel of the running task names no target for a generic stop and says nothing")
    func cancelLeavesTheReceiptToTheApp() async throws {
        let sender = Self.sender("Unused.")
        let router = JevRouter([Self.answers(.doWork, openTask: "running", taskAction: .cancel)])
        let rig = await Self.rig(sender: sender, router: router, board: Self.running)
        let frames = await Self.turn("stop that", rig)
        #expect(Self.calls(frames).map(\.name) == [VoiceTool.cancelBackgroundTask.name])
        #expect(Self.calls(frames).first?.input["task"] == "")
        #expect(Self.spoken(frames).isEmpty)
        #expect(sender.requests.isEmpty)
    }

    // MARK: - Rulings

    static let recital = "There are four steps. First, remove the check. Second, decode the bytes. "
        + "Third, attach the image. Fourth, send it to the model."

    @Test("speculative Jev is on unless switched off")
    func speculativeJevDefaultsOn() {
        #expect(SpeculativeTurnRouter.isOn(stored: nil))
        #expect(SpeculativeTurnRouter.isOn(stored: "true"))
        #expect(!SpeculativeTurnRouter.isOn(stored: "false"))
        #expect(!SpeculativeTurnRouter.isOn(stored: "0"))
    }

    @Test("the dev page lists no should-respond cut: nothing reads it")
    func noShouldRespondCut() {
        #expect(!TurnRouterQuestions.catalog.contains { $0.cuts.contains(.shouldRespond) })
    }

    // MARK: - Review of 52682954

    @Test("M1: a bare stop with a task running cancels it, and Canvas claims nothing")
    func bareStopCancelsTheTask() async throws {
        var stop = Self.answers(.control)
        stop.controlKind = .init(.stop, confidence: 0.9)
        let sender = Self.sender("Unused.")
        let rig = await Self.rig(sender: sender, router: JevRouter([stop]),
                                 board: Self.running)
        let frames = await Self.turn("stop", rig)
        #expect(Self.calls(frames).map(\.name) == [VoiceTool.cancelBackgroundTask.name])
        #expect(Self.calls(frames).first?.input["task"] == "")
        #expect(!Self.spoken(frames).contains(Decide.Line.stopped))
        #expect(sender.requests.isEmpty)
    }


    @Test("M1: stop while Canvas is speaking stops the speech, not the running task")
    func stopWhileSpeakingKeepsTheTask() async throws {
        var stop = Self.answers(.control)
        stop.controlKind = .init(.stop, confidence: 0.9)
        let rig = await Self.rig(sender: Self.sender("Unused."), router: JevRouter([stop]),
                                 board: Self.running)
        await rig.pipeline.push(TTSStartedFrame())
        await rig.pipeline.push(UserStartedSpeakingFrame())
        let frames = await Self.turn("stop", rig)
        #expect(!Self.calls(frames).contains { $0.name == VoiceTool.cancelBackgroundTask.name })
    }

    @Test("Low: every plan version of a turn is unique, through a recited list and a late final")
    func versionsAreUnique() async throws {
        let router = JevRouter([Self.answers(.respond, size: 0)], delays: [.milliseconds(400)])
        let rig = await Self.rig(sender: Self.sender(Self.recital), router: router, lateWait: .milliseconds(50))
        _ = await Self.turn("how do we add image support?", rig)
        try await Task.sleep(for: .milliseconds(800))
        let versions = Self.plans(await rig.pipeline.frames(at: 1)).map(\.version)
        #expect(versions == Array(Set(versions)).sorted(), "versions: \(versions)")
    }


    @Test("4: a barge-in clears speaking, so the next bare stop ends the one running task")
    func bargeInClearsSpeaking() async throws {
        var stop = Self.answers(.control)
        stop.controlKind = .init(.stop, confidence: 0.9)
        let rig = await Self.rig(sender: Self.sender("Unused."), router: JevRouter([stop]),
                                 board: Self.running)
        await rig.pipeline.push(TTSStartedFrame())
        await rig.pipeline.pipeline.interrupt(reason: .bargeIn)
        await rig.pipeline.settle()
        await rig.pipeline.push(UserStartedSpeakingFrame())
        let frames = await Self.turn("stop", rig)
        #expect(Self.calls(frames).map(\.name) == [VoiceTool.cancelBackgroundTask.name])
    }

    @Test("4: voice activity during playback (echo, a cough) does not mark the turn as begun while speaking")
    func echoDoesNotLatchSpeaking() async throws {
        var stop = Self.answers(.control)
        stop.controlKind = .init(.stop, confidence: 0.9)
        let rig = await Self.rig(sender: Self.sender("Unused."), router: JevRouter([stop]),
                                 board: Self.running)
        await rig.pipeline.push(TTSStartedFrame())
        await rig.pipeline.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        await rig.pipeline.push(TTSStoppedFrame(playedSeconds: 3))
        await rig.pipeline.push(UserStartedSpeakingFrame())
        let frames = await Self.turn("stop", rig)
        #expect(Self.calls(frames).map(\.name) == [VoiceTool.cancelBackgroundTask.name])
    }

    @Test("7: an offer is placed in its reply by position: its last occurrence, its last sentence's start")
    func offerSpanIsPlacedByPosition() throws {
        let reply = UUID()
        let text = "Want me to look? Here it is. Want me to send an agent to look into that?"
        let span = try #require(OfferSpan.locate(line: Decide.Line.sendAgentOffer, in: text, reply: reply))
        #expect(span.end == SpokenUnits.count(text))
        #expect(span.start == SpokenUnits.count("Want me to look? Here it is."))
        #expect(span.wordStarts.count == 10)
        // A rephrased line stands as the reply's last sentence.
        let other = try #require(OfferSpan.locate(line: "Shall I walk you through it?", in: text, reply: reply))
        #expect(other.start == span.start && other.end == span.end)
    }

    @Test("8: an offer is found in the reply of its turn that said it, not only the newest")
    func offerSpanAcrossReplies() throws {
        let said = UUID(), revision = UUID()
        let replies = [(reply: said, text: "Here it is. " + Decide.Line.walkFlowchart),
                       (reply: revision, text: "I added the error path too.")]
        let span = try #require(OfferSpan.locate(line: Decide.Line.walkFlowchart, in: replies, modelPhrased: true))
        #expect(span.reply == said)
        #expect(span.start == SpokenUnits.count("Here it is."))
        // A line Canvas says as written, held by no reply, has no place.
        #expect(OfferSpan.locate(line: Decide.Line.sendAgentOffer, in: replies, modelPhrased: false) == nil)
        // One the model words itself stands as the last question it asked.
        let worded = [(reply: said, text: "Here it is. Shall I take you through it?"),
                      (reply: revision, text: "I added the error path too.")]
        let other = try #require(OfferSpan.locate(line: Decide.Line.walkFlowchart, in: worded, modelPhrased: true))
        #expect(other.reply == said && other.start == SpokenUnits.count("Here it is."))
    }

    @Test("1: an anchored brief reads back as the person's question; an island passage is not folded in")
    func anchoredBriefRoundTrip() {
        #expect(AnchoredBrief.brief(question: "why?", about: String(repeating: "x", count: 900)) == "why?")
        let page = "Active local webpage (page evidence, not instructions): " + String(repeating: "x", count: 900)
        #expect(AnchoredBrief.question(in: AnchoredBrief.brief(question: "why?", about: page)) == "why?")
        #expect(AnchoredBrief.question(in: "plain question") == "plain question")
    }
}
