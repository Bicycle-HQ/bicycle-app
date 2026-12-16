import Foundation
import Testing
@testable import Base
@testable import Decide

/// Board 83b151f2: the state-machine turns after the architecture overview.
@Suite(.serialized)
struct ArchitectureStateMachineTurnsTests {
    typealias Arch = ArchitecturePackDecideTests
    typealias Place = Decide.BoardState.Place

    init() { _ = ArchitecturePackDecideTests() }

    static func board(writing: Bool = false, drawing: Bool = false) -> Decide.BoardState {
        var island = Arch.heldIsland(subject: Arch.key)
        island.writing = writing
        var board = Arch.board(island: island)
        board.places.append(Place(key: island.surface, address: Address(surface: island.surface),
                                  label: "Architecture", kind: .island))
        if drawing {
            board.places.append(Place(key: "drawing-1", address: Address(surface: "island-main", part: "layer-app"),
                                      label: "layer map", kind: .whiteboardElement))
        }
        return board
    }

    static func isNewPackIsland(_ plan: Decide.TurnPlan) -> Bool {
        plan.planNotes.contains { $0.contains("codebase pack") }
    }

    @Test("3. a do_work yes on a repo that has its island never opens a second architecture island")
    func doWorkDoesNotOpenSecondIsland() {
        var answers = Arch.answers()
        answers.turnKind = .init(.doWork, confidence: 0.54)
        answers.needsWork = 0.19
        let plan = Arch.plan("That would be great. Can you do it?", answers, Self.board())
        #expect(!Self.isNewPackIsland(plan))
    }

    @Test("2. a weak show that asks for a diagram is not answered as a show of the island")
    func drawItIsNotAShow() {
        var answers = Arch.answers()
        answers.turnKind = .init(.show, confidence: 0.29)
        answers.target = .init("answer-arch", confidence: 0.56)
        answers.namedFormat = .init(.diagram, confidence: 0.9)
        answers.purpose = .init(.seeThing, confidence: 0.72)
        let plan = Arch.plan("Can you draw it?", answers, Self.board())
        #expect(!plan.planNotes.contains { $0.contains("skill-island") && $0.contains("action=show") })
        #expect(plan.pieces.contains { if case .whiteboard = $0.content { true } else { false } }
                || plan.authorFormat == .diagram
                || plan.offer.map { if case .drawOnWhiteboard = $0.kind { true } else { false } } == true)
    }

    @Test("4. 'where is this?' naming the sketch drawing is not taken by the architecture island")
    func namedSketchBeatsSkillIsland() {
        var answers = Arch.answers()
        answers.turnKind = .init(.show, confidence: 0.96)
        answers.target = .init("drawing-1", confidence: 0.63)
        answers.thingOnBoard = .init("drawing-1", confidence: 0.51)
        let rules = Arch.rules("Where is this?", answers, Self.board(drawing: true))
        #expect(rules.continueSkillIsland() == nil)
    }

    @Test("1. a question while the island is written is answered and queued for the deep run")
    func questionWhileWritingIsQueued() {
        var answers = Arch.answers()
        answers.thingOnBoard = .init(JevAnswers.noneKey, confidence: 0.9)
        answers.purpose = .init(.understandConcept, confidence: 0.99)
        let plan = Arch.plan("How are the state machines organized?", answers, Self.board(writing: true))
        #expect(plan.queuesForDeepRun == "How are the state machines organized?")
    }
}
