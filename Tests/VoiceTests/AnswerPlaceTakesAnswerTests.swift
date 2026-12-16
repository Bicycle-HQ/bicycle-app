import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import Stage

// An answer goes only into an island that can take it; an activity log or a streaming note is never amended.

private let islandID = "doc-af8c"
private let island = Address(surface: islandID)

private func board(_ source: IslandDocument.Source, status: IslandDocument.Status = .complete) -> Decide.BoardState {
    let object = CanvasObject(
        id: islandID, kind: .island, frame: BoardRect(x: 0, y: 0, width: 400, height: 300),
        label: "The note where you left off", author: .model,
        island: .init(minimized: false, islandType: "openui",
                      document: IslandDocument(text: "root = Card([p])\np = Prose(\"Notes.\")", status: status,
                                               source: source)))
    return AppBoardStateProvider.snapshot(objects: [object], islandInView: nil, subjectIsland: nil,
                                          openTasks: [], walks: WalkStacks())
}

private func turn(_ source: Decide.TurnSource = .speech) -> Decide.Turn {
    Decide.Turn(id: UUID(), text: "Add the answer to the note", by: .localPerson, source: source,
                anchors: [island], at: Date(timeIntervalSince1970: 1))
}

private func answers(size: Double = 2.5) -> JevAnswers {
    var answers = JevAnswers(turnKind: .init(.respond, confidence: 0.9), taskSpecified: 0.6, needsWork: 0.09,
                             target: .init(island.optionKey, confidence: 0.9),
                             thingOnBoard: .init("none", confidence: 0.87),
                             answerSize: .init(score: size, confidence: 0.8))
    answers.probabilities = ["target": [island.optionKey: 0.9]]
    return answers
}

private func plan(_ board: Decide.BoardState, size: Double, source: Decide.TurnSource = .speech) -> Decide.TurnPlan {
    Decide.plan(.turn(turn(source), answers(size: size), moment: .final, previous: nil), board, .shipped,
                channels: .shipped)
}

private func rules(_ board: Decide.BoardState) -> Decide.TurnRules {
    Decide.TurnRules(turn: turn(), answers: answers(), board: board, t: .shipped, channels: .shipped,
                     source: .final, version: 1, previous: nil)
}

private let activity = board(.activity(runID: UUID()))
private let authored = board(.authored(jobID: UUID(), model: "m"))

@Suite("An answer goes only into an island that takes it")
struct AnswerPlaceTakesAnswerTests {

    @Test("an authored note takes the answer")
    func authoredAmended() {
        #expect(plan(board(.authored(jobID: UUID(), model: "m")), size: 2.5).placement == .amend(island))
    }

    @Test("an activity island or a streaming note is never amended; the answer gets a new island")
    func notAuthoredMintsNew() {
        #expect(plan(board(.activity(runID: UUID())), size: 2.5).placement == .newIsland)
        #expect(plan(board(.authored(jobID: UUID(), model: "m"), status: .streaming), size: 2.5).placement
                == .newIsland)
    }

    @Test("the place built for an activity island says it takes no answer")
    func placeFact() {
        let place = board(.activity(runID: UUID())).places.first { $0.address == island }
        #expect(place?.takesAnswer == false)
    }

    @Test("a chip clicked on an activity island gets a new island; on a note it adds to the note")
    func chipClick() {
        #expect(plan(activity, size: 2.5, source: .click).placement == .newIsland)
        #expect(plan(authored, size: 2.5, source: .click).placement == .amend(island))
    }

    @Test("the island answer form never amends an island that takes no answer")
    func islandAnswerForm() {
        #expect(rules(activity).islandAnswer().placement == .newIsland)
        #expect(rules(authored).islandAnswer().placement == .amend(island))
    }
}
