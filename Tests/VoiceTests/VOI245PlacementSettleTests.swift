import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import Compose

// The pause plan minted a new island, the final Jev read pointed at the island already answering it (target
// 0.49, below the floor), and the revision was "none", so a second island was made while the voice said "you
// got an island earlier".

private let islandID = "answer-534253f6"
private let island = Address(surface: islandID)
private let followUp = "How does Canvas decide whether to answer me right away or create an island?"

private let document = """
root = Card([header, overview, followUps])
header = CardHeader("Canvas at ten thousand feet", "")
overview = Prose("Canvas is a macOS voice workspace built around a board.")
followUps = FollowUpBlock([followUp1])
followUp1 = FollowUpItem("\(followUp)")
"""

private func board() -> Decide.BoardState {
    let object = CanvasObject(
        id: islandID, kind: .island, frame: BoardRect(x: 0, y: 0, width: 400, height: 300),
        label: "Canvas at ten thousand feet", author: .model,
        island: .init(minimized: false, islandType: "openui",
                      document: IslandDocument(text: document, status: .complete,
                                               source: .authored(jobID: UUID(), model: "m"))))
    return AppBoardStateProvider.snapshot(objects: [object], islandInView: nil, subjectIsland: nil,
                                          openTasks: [], walks: WalkStacks())
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}

private let turnID = UUID()
private let words = "Can you give me a ten thousand feet overview of the system?"

private func turn(_ text: String = words, origin: String? = nil) -> Decide.Turn {
    var turn = Decide.Turn(id: turnID, text: text, by: .localPerson, source: origin == nil ? .speech : .click,
                           anchors: [], at: Date(timeIntervalSince1970: 1))
    turn.origin = origin
    return turn
}

private func plan(_ turn: Decide.Turn, _ answers: JevAnswers, moment: Decide.PlanSource,
                  previous: Decide.TurnPlan? = nil) -> Decide.TurnPlan {
    Decide.plan(.turn(turn, answers, moment: moment, previous: previous), board(), .shipped, channels: .shipped)
}

private func respond(target: String, _ targetConfidence: Double, size: Double, answered: String = "none",
                     _ answeredConfidence: Double = 0.87, named: JevAnswers.NamedPlace? = nil) -> JevAnswers {
    JevAnswers(turnKind: .init(.respond, confidence: 0.9), taskSpecified: 0.6, needsWork: 0.09,
               target: .init(target, confidence: targetConfidence),
               thingOnBoard: .init(answered, confidence: answeredConfidence),
               namedPlace: named.map { .init($0, confidence: 0.9) },
               answerSize: .init(score: size, confidence: 0.8))
}

private let pauseAnswers = respond(target: "none", 0.52, size: 2.5, answered: "none", 0.83)
private let finalAnswers = respond(target: island.optionKey, 0.49, size: 1.97)

@Suite("VOI-245: placement settle and follow-up origin")
struct VOI245PlacementSettleTests {

    @Test("v17 replay: pause new island, final points at the existing island (weak): the final wins, no second island")
    func finalExistingIslandWins() {
        let pause = plan(turn(), pauseAnswers, moment: .pause)
        #expect(pause.placement == .newIsland)
        let final = plan(turn(), finalAnswers, moment: .final, previous: pause)
        #expect(final.placement == .amend(island))
        #expect(final.placementPick?.strength == .weak)
        let settled = Decide.settlePlacement(pause: pause, final: final)
        #expect(settled == final)
        let revision = Decide.revise(pause: pause, final: settled, pauseRan: true)
        #expect(revision.withdrawn.contains { if case .openIsland = $0 { true } else { false } })
        #expect(!revision.plan.actions.contains { if case .openIsland = $0 { true } else { false } })
        #expect(revision.plan.actions.contains(.amend(island)))
    }

    @Test("a weak island guess (0.3, below islandGuessFloor) still makes a new island; at 0.49 over none 0.42 it does not")
    func islandGuessFloor() {
        let low = plan(turn(), respond(target: island.optionKey, 0.3, size: 2.5), moment: .final)
        #expect(low.placement == .newIsland)
        var v17 = respond(target: island.optionKey, 0.49, size: 1.97)
        v17.probabilities = ["target": [island.optionKey: 0.49, "none": 0.42]]
        #expect(plan(turn(), v17, moment: .final).placement == .amend(island))
        var underNone = respond(target: island.optionKey, 0.45, size: 2.5)
        underNone.probabilities = ["target": [island.optionKey: 0.45, "none": 0.46]]
        #expect(plan(turn(), underNone, moment: .final).placement == .newIsland)
    }

    @Test("a pause placement from something named stays against a weak final guess")
    func strongPauseKept() {
        let pause = plan(turn("Put the overview on a new island"),
                         respond(target: "none", 0.52, size: 2.5, named: .island), moment: .pause)
        #expect(pause.placement == .newIsland)
        #expect(pause.placementPick?.strength == .strong)
        let final = plan(turn("Put the overview on a new island"), finalAnswers, moment: .final, previous: pause)
        #expect(final.placement == .amend(island))
        let settled = Decide.settlePlacement(pause: pause, final: final)
        #expect(settled.placement == .newIsland)
        #expect(Decide.revise(pause: pause, final: settled, pauseRan: true).isNone)
    }

    @Test("a new island whose author started is withdrawn when the final plan points at an existing island")
    func startedIslandWithdrawn() {
        let pause = plan(turn(), pauseAnswers, moment: .pause)
        let final = plan(turn(), finalAnswers, moment: .final, previous: pause)
        #expect(ReplyProcessor.withdrawsStartedIsland(current: pause, final: final))
        #expect(!ReplyProcessor.withdrawsStartedIsland(current: pause, final: pause))
        // The withdraw reaches the job once its island is placed, and once only.
        let visual = PendingVisual()
        let calls = Calls()
        visual.withdraw()
        visual.onWithdraw = { calls.add() }
        visual.withdraw()
        #expect(calls.count == 1)
        #expect(visual.isWithdrawn)
    }

    @Test("a follow-up click never counts its origin island as answering it")
    func originNotAnswered() {
        let answers = respond(target: island.optionKey, 0.66, size: 2.87, answered: island.optionKey, 0.76)
        // Without an origin the view does not move there either.
        let spoken = plan(turn(followUp + " now"), answers, moment: .final)
        #expect(!spoken.actions.contains(.show(island)))
        // From a click on that island it is answered with new depth.
        let clicked = plan(turn(followUp, origin: islandID), answers, moment: .final)
        #expect(!clicked.actions.contains(.show(island)))
        #expect(clicked.placement == .amend(island))
        // The same when the spoken words are one of the island's own follow-ups.
        let said = plan(turn(followUp), answers, moment: .final)
        #expect(!said.actions.contains(.show(island)))
        #expect(said.placement == .amend(island))
    }
}
