import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import Compose
@testable import Decide

// Find what the person asks to see in steps.

private let mainComponentsID = "answer-593a8485"
private let tenThousandID = "answer-c67c02a5"

private let mainComponentsDocument = """
root = Card([h, p, tbl, lst])
h = CardHeader("Main components of Canvas", "")
p = Prose("Canvas has a voice loop, a board and agents.", [])
tbl = Table([c1, c2])
c1 = Col("Part", ["Voice", "Board", "Agents"])
c2 = Col("Role", ["Talks", "Shows", "Works"])
lst = ListBlock([i1, i2])
i1 = ListItem("Voice loop", "hears and speaks")
i2 = ListItem("Board", "holds islands")
"""

private let tenThousandDocument = """
root = Card([h, flow, parts])
h = CardHeader("Canvas, ten thousand feet", "")
flow = Flow(flowNodes, flowEdges, "One turn, from mic to island")
flowNodes = [mic, jev, isl]
mic = FlowNode("mic", "Mic", "")
jev = FlowNode("jev", "Jev", "")
isl = FlowNode("isl", "Island", "")
flowEdges = [e1, e2]
e1 = FlowEdge("mic", "jev", "")
e2 = FlowEdge("jev", "isl", "")
parts = Table([pc1])
pc1 = Col("Part", ["Mic", "Jev"])
"""

private func island(_ id: String, _ label: String, _ text: String, x: Double) -> CanvasObject {
    CanvasObject(id: id, kind: .island, frame: BoardRect(x: x, y: 0, width: 400, height: 300), label: label,
                 author: .model,
                 island: .init(minimized: false, islandType: "openui",
                               document: IslandDocument(text: text, status: .complete,
                                                        source: .authored(jobID: UUID(), model: "m"))))
}

/// The island in view is "Main components of Canvas", which has no diagram; "Canvas, ten thousand feet" has one.
private func v11Board() -> Decide.BoardState {
    AppBoardStateProvider.snapshot(
        objects: [island(mainComponentsID, "Main components of Canvas", mainComponentsDocument, x: 0),
                  island(tenThousandID, "Canvas, ten thousand feet", tenThousandDocument, x: 600)],
        islandInView: mainComponentsID, subjectIsland: mainComponentsID, openTasks: [], walks: WalkStacks())
}

private let utterance = "Can you show me the diagram of the components that you had shown me before?"

private func showPlan(_ address: Address, version: Int = 1, source: Decide.PlanSource = .pause) -> Decide.TurnPlan {
    Decide.TurnPlan(intent: .show(address), pieces: [], placement: .none, voiceBudget: .short,
                    actions: [.show(address)], walk: nil, source: source, version: version, actor: .localPerson)
}

private func answerPlan(version: Int = 2) -> Decide.TurnPlan {
    Decide.TurnPlan(intent: .answer, pieces: [Decide.Piece(id: "voice", channel: "voice", content: .voice)], placement: .none,
                    voiceBudget: .short, actions: [], walk: nil, source: .final, version: version,
                    actor: .localPerson)
}

/// Answers a place-step call with `pick(options)`, and records each call's option keys.
private final class StepRouter: SplitJevRouter, @unchecked Sendable {
    let pick: @Sendable ([String]) -> String?
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var calls: [[String]] { lock.withLock { _calls } }

    init(pick: @escaping @Sendable ([String]) -> String?) { self.pick = pick }

    func finalAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
        let context = VoiceTurnAnswers.questionContext(for: input)
        let keys = context.places.map(\.key)
        lock.withLock { _calls.append(keys) }
        return JevAnswers(target: pick(keys).map { JevAnswers.Choice($0, confidence: 0.9) })
    }
}

@Suite("VOI-239: place, then thing, then part")
struct VOI239PlaceWalkTests {

    @Test("v11 replay: Jev picks the ten-thousand-feet island; its one flow block is shown without a part call")
    func v11Replay() async throws {
        let board = v11Board()
        let router = StepRouter { _ in nil }
        var input = VoiceTurnRoutingInput(utterance: utterance, messages: [], availableContext: "")
        input.board = board
        let started = showPlan(Address(surface: tenThousandID))
        let refined = await DecideProcessor.placeWalk(started, board: board, words: utterance, answers: nil,
                                                   input: input, router: router, trace: { _ in })
        #expect(refined.intent == .show(Address(surface: tenThousandID, part: "flow")))
        #expect(refined.actions == [.show(Address(surface: tenThousandID, part: "flow"))])
        // The words name a diagram and the island has one: picked in code.
        #expect(router.calls.isEmpty)
    }

    @Test("step 1 offers surfaces only, each with a 'Holds:' description of its structures")
    func stepOneOffersSurfaces() throws {
        let context = JevAnswers.QuestionContext(board: v11Board(), person: .localPerson)
        #expect(Set(context.places.map(\.key)) == [mainComponentsID, tenThousandID])
        let ten = try #require(context.places.first { $0.key == tenThousandID })
        #expect(ten.label.hasPrefix("Canvas, ten thousand feet. Holds: "))
        #expect(ten.label.contains("the flow diagram 'One turn, from mic to island'"))
        #expect(ten.label.utf8.count <= 220)
        let target = try #require(JevAnswers.questions(for: context)["target"] as? [String: Any])
        let criteria = try #require(target["criteria"] as? [String: String])
        #expect(!criteria.keys.contains { $0.contains("#") }, "no block keys in step 1: \(criteria.keys.sorted())")
        #expect(criteria[JevAnswers.newIslandKey] != nil)
    }

    @Test("flow node statements are parts under their diagram, not places")
    func flowNodesAreParts() throws {
        let board = v11Board()
        for node in ["mic", "jev", "isl", "flowNodes", "flowEdges", "e1"] {
            #expect(!board.places.contains { $0.address == Address(surface: tenThousandID, part: node) },
                    "\(node) is not a place")
        }
        let mic = try #require(board.parts.first { $0.address == Address(surface: tenThousandID, part: "mic") })
        #expect(mic.label == "the Mic node, in the flow diagram 'One turn, from mic to island'")
        let row = try #require(board.parts.first { $0.address == Address(surface: mainComponentsID, part: "tbl:r2") })
        #expect(row.label.contains("Board"))
        #expect(board.parts.contains { $0.address == Address(surface: mainComponentsID, part: "lst:i1") })
    }

    @Test("a final plan whose target changed to none revises the pause plan")
    func targetChangeRevises() {
        let pause = showPlan(Address(surface: mainComponentsID))
        let revision = Decide.revise(pause: pause, final: answerPlan(), pauseRan: true)
        #expect(!revision.isNone)
        #expect(revision.plan.intent == .answer)
    }

    @Test("a show that moved nothing: the voice is told the view did not move, and no move is claimed")
    func nothingMovedLine() {
        let board = v11Board()
        let plan = showPlan(Address(surface: mainComponentsID), source: .final)
        let prompt = ReplyProcessor.voicePrompt(plan, ran: [], board: board, canRecall: false)
        #expect(prompt.contains("The view did not move"))
        #expect(!prompt.lowercased().contains("the view moved to"))
    }

    @Test("a root show of the island already in view and centred moves nothing")
    @MainActor
    func centredRootShowMovesNothing() {
        let coordinator = CanvasCoordinatorRegistryTests.coordinator(UUID())
        coordinator.canvas.viewportSize = BoardSize(width: 800, height: 600)
        coordinator.canvas.islands = [island(mainComponentsID, "Main components of Canvas", mainComponentsDocument,
                                             x: 2000)]
        let root = Address(surface: mainComponentsID)
        #expect(coordinator.canvas.showRequested(root), "the first show centres it")
        #expect(!coordinator.canvas.showRequested(root), "already in view and centred: nothing moved")
    }

    @Test("retry: the chosen island has no diagram, Jev gives no runner-up; the only diagram on the board is shown")
    func retryFindsOnlyDiagram() async {
        let board = v11Board()
        let router = StepRouter { _ in nil }
        var input = VoiceTurnRoutingInput(utterance: utterance, messages: [], availableContext: "")
        input.board = board
        let started = showPlan(Address(surface: mainComponentsID))
        let refined = await DecideProcessor.placeWalk(started, board: board, words: utterance, answers: nil,
                                                   input: input, router: router, trace: { _ in })
        #expect(refined.intent == .show(Address(surface: tenThousandID, part: "flow")))
    }
}
