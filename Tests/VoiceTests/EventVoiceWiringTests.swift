import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Decide
@testable import Stage
@testable import Compose
@testable import CanvasAssembly
@testable import TestSupport

// T6b: an edit's response is spoken.

/// Records what the runner hands on.
private actor VoiceOutlet: NoticeOutlet {
    private(set) var frames: [(frame: EventVoiceFrame, urgency: Urgency)] = []
    private(set) var lines: [String] = []

    func speak(_ text: String, urgency: Urgency, event: Decide.Event) async { lines.append(text) }
    func record(_ text: String, urgency: Urgency, event: Decide.Event) async {}
    func decide(question: String, options: [String], task: UUID?) async {}
    func respond(_ frame: EventVoiceFrame, urgency: Urgency, event: Decide.Event) async -> Bool {
        frames.append((frame, urgency))
        return true
    }
}

/// Plays every utterance in full at once.
private actor InstantSpeaker: Speaker {
    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        Heard(playbacks: [UtterancePlayback(
            tag: UtteranceTag(id: 0, owner: utterance.owner, text: utterance.text), outcome: .complete)])
    }
}

private actor Counter {
    private(set) var count = 0
    func bump() { count += 1 }
}

@Suite("Edit responses are spoken (VOI-231 T6b)")
struct EventVoiceWiringTests {

    static let sketch = EditResponseTests.sketch
    static func address(_ part: String) -> Address { EditResponseTests.address(part) }
    static let edgeAF = address("user-af")
    static let note = "The person added an arrow from A to F on the whiteboard."
    static var board: Decide.BoardState { EditResponseTests.bfsBoard(notes: [edgeAF: note]) }

    // MARK: - The runner

    @Test("a change is planned on the board the provider gives: the walk's restart offer is in the plan")
    func changeReadsTheProvidedBoard() async throws {
        let outlet = VoiceOutlet()
        let event = Decide.Event.change(Self.edgeAF, by: .localPerson, .added(.edge), .waitForPause)
        await EventPlanRunner.run(event, outlet: outlet, board: Self.board)
        let handed = try #require(await outlet.frames.first)
        #expect(handed.frame.plan.offer?.kind == .restartWalk(root: EditResponseTests.bfsRoot))
        #expect(handed.frame.plan.eventContext?.contains("breadth-first search from A") == true)
        #expect(handed.frame.plan.eventContext?.contains("added an arrow from A to F") == true)
    }

    @Test("the runner's board provider is asked for the event it plans")
    func runnerAsksItsProvider() async throws {
        let outlet = VoiceOutlet()
        let board = Self.board
        let runner = EventPlanRunner(outlet: outlet, board: { _ in board })
        runner.receive(.change(Self.edgeAF, by: .localPerson, .added(.edge), .waitForPause))
        #expect(await waitUntil(3) { await !outlet.frames.isEmpty })
        #expect(await outlet.frames.first?.frame.plan.offer?.kind == .restartWalk(root: EditResponseTests.bfsRoot))
    }

    @Test("a voice piece reaches the voice outlet as an EventVoiceFrame with its urgency, and no fixed line")
    func voicePieceReachesTheOutlet() async throws {
        for urgency in [Urgency.waitForPause, .interrupt] {
            let outlet = VoiceOutlet()
            await EventPlanRunner.run(.change(Self.edgeAF, by: .localPerson, .added(.edge), urgency),
                                      outlet: outlet, board: Self.board)
            let frames = await outlet.frames
            #expect(frames.count == 1)
            #expect(frames.first?.urgency == urgency)
            #expect(frames.first.map { ReplyProcessor.isEventVoice($0.frame.plan) } == true)
            #expect(await outlet.lines.isEmpty)
        }
    }

    // MARK: - The voice model's request

    @Test("the event reply carries the conversation's recent history before the event note")
    func eventReplyCarriesHistory() async throws {
        let plan = EditResponseTests.plan(.added(.edge), at: "user-af", board: Self.board)
        let sender = DecideWiringTests.sender("The shortest path to F is one step now. Should I run the search again?")
        let rig = await DecideWiringTests.rig(sender: sender, router: DecideWiringTests.JevRouter([]),
                                              board: Self.board, staging: DecideWiringTests.FakeStaging())
        let history = [ConversationMessage(role: .user, text: "show me breadth-first search from A"),
                       ConversationMessage(role: .assistant, text: "Let me walk you through it on the whiteboard.")]
        await rig.pipeline.push(EventVoiceFrame(plan: plan, history: history))
        _ = await waitUntil(5) { await DecideWiringTests.ends(rig) > 0 }
        await rig.pipeline.settle()

        let messages = try TypedTurnTests.messages(try #require(sender.requests.first))
        #expect(messages.count >= 3, "messages: \(messages)")
        #expect(messages.first?.contains("show me breadth-first search from A") == true)
        #expect(messages.contains { $0.contains("Let me walk you through it on the whiteboard.") })
        #expect(messages.last?.contains("[Canvas noticed]") == true)
    }

    // MARK: - Yes to the restart offer an edit raised

    static func yes(_ board: Decide.BoardState) -> Decide.TurnPlan {
        let turn = Decide.Turn(id: UUID(), text: "yes", by: .localPerson, source: .speech, anchors: [], at: Date())
        return Decide.plan(.turn(turn, nil, moment: .final, previous: nil), board, .shipped, channels: .shipped)
    }

    @Test("yes to an edit's restart offer writes the walk again from the drawing as it is now")
    func yesAfterEditRewritesTheWalk() throws {
        var board = Self.board
        board.pendingOffer = Decide.Offer(asked: "Should I run the search again?",
                                          kind: .restartWalk(root: EditResponseTests.bfsRoot), afterEdit: true)
        let plan = Self.yes(board)

        #expect(plan.intent == .offerReply(.accept))
        #expect(plan.voiceBudget == .oneAcknowledgingLine)
        let drawing = try #require(plan.pieces.first { if case .whiteboard = $0.content { true } else { false } })
        guard case let .whiteboard(request) = drawing.content else { return }
        #expect(request.hasPrefix("breadth-first search from A"), "request: \(request)")
        #expect(request.contains("added an arrow from A to F"))
        #expect(drawing.drawing == .edit(Address(surface: Self.sketch)))
        #expect(plan.pieces.contains { if case .steps = $0.content { true } else { false } })
        #expect(plan.walk?.root == EditResponseTests.bfsRoot)
        #expect(plan.walk?.autoplay == true)
    }

    @Test("yes to a restart offer no edit raised still replays the walk from its first step")
    func yesWithoutEditReplays() {
        var board = Self.board
        board.pendingOffer = Decide.Offer(asked: "Want me to start again from the top?",
                                          kind: .restartWalk(root: EditResponseTests.bfsRoot))
        let plan = Self.yes(board)
        #expect(plan.intent == .offerReply(.accept))
        #expect(plan.voiceBudget == .walk)
        #expect(!plan.pieces.contains { if case .whiteboard = $0.content { true } else { false } })
    }

    @Test("the change plan's restart offer says it came from an edit")
    func changeOfferIsAfterEdit() {
        let plan = EditResponseTests.plan(.added(.edge), at: "user-af", board: Self.board)
        #expect(plan.offer?.afterEdit == true)
    }

    @Test("end to end: the edit's question is held, a yes sends the whiteboard the rewrite request")
    func yesSendsTheRewriteToTheWhiteboard() async throws {
        let plan = EditResponseTests.plan(.added(.edge), at: "user-af", board: Self.board)
        let question = "The shortest path to F is one step now. Should I run the search again?"
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([question]),
                                                  ToolMarkupTests.textStream(["Running it again on the new drawing."])])
        let rig = await DecideWiringTests.rig(sender: sender, router: DecideWiringTests.JevRouter([]),
                                              board: Self.board, staging: DecideWiringTests.FakeStaging())
        await rig.pipeline.push(EventVoiceFrame(plan: plan))
        _ = await waitUntil(5) { await DecideWiringTests.ends(rig) > 0 }
        await rig.pipeline.settle()
        #expect(await rig.llm.heldOfferForTests?.afterEdit == true)

        // The question is the reply's last sentence; its audio played to the end.
        let frames = await DecideWiringTests.turn("yes", rig, heard: ["Should I run the search again?"])
        let shown = frames.compactMap { ($0 as? PresentationRequestFrame)?.request }
        let request = try #require(shown.first, "frames: \(frames.map { "\(type(of: $0))" }) trace: \(rig.trace.lines.suffix(25))")
        #expect(request.question.hasPrefix("breadth-first search from A"), "question: \(request.question)")
        #expect(request.question.contains("added an arrow from A to F"))
        #expect(request.drawing == .edit(Address(surface: Self.sketch)))
    }

    // MARK: - Staging the rewrite

    @Test("staging the rewrite puts the played walk's drawing back first and marks a process for the presenter")
    func stagingResetsThePlayedWalk() async throws {
        let root = EditResponseTests.bfsRoot
        let steps = [Self.address("a"), Self.address("b")]
        let store = WalkStore()
        await store.push(Walk(root: root, steps: steps, autoplay: true), for: .localPerson)
        let player = WalkPlayer(store: store, speaker: InstantSpeaker())
        let resets = Counter()
        await player.register(root: root, steps: steps.map { WalkStepPlayback(address: $0, narration: "", apply: { true }) },
                              reset: { await resets.bump(); return true })
        _ = await player.play(root: root, from: 0)
        #expect(await resets.count == 0)

        let process = WhiteboardProcessIntent()
        let staging = AppPlanStaging(walks: store, player: player, process: process, show: { _ in true })
        var board = Self.board
        board.pendingOffer = Decide.Offer(asked: "Should I run the search again?",
                                          kind: .restartWalk(root: root), afterEdit: true)
        _ = await staging.stage(Self.yes(board))

        #expect(await resets.count == 1, "the old walk's end state is undone before the drawing is read")
        let decided = process.process(question: "breadth-first search from A")
        #expect(decided.stepwise && !decided.startOver, "a fresh script, not the stored one")
    }
}
