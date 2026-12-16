import Foundation
import Testing
@testable import Base
@testable import Decide

@Suite(.serialized)
struct ExistingExampleQuestionTests {
    init() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills")
        PresentationSkillRegistry.shared.loadAtLaunch(
            builtInRoot: root, home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    private func board(subject: String) throws -> Decide.BoardState {
        let form = try #require(ExampleForm.parse([
            "things": [["id": "first", "label": "First"], ["id": "second", "label": "Second"]],
            "holders": [["id": "active", "label": "Active", "holds": ["first", "second"]]],
            "steps": [["title": "Remove tail", "do": [["op": "take", "thing": "second"]]]]
        ]))
        let record = try #require(form.lowered().record)
        var board = Decide.BoardState(places: [
            .init(key: "picture", address: Address(surface: "sketch", part: "active"),
                  label: "The current example", kind: .whiteboardElement)
        ])
        board.packWalk = .init(skill: "learn", subject: subject, record: record,
                               focus: Address(surface: "sketch", part: "active"))
        // The native adapter can supply a companion whose subject is not populated yet.
        board.skillIsland = .init(surface: "companion", skill: "learn", subject: nil,
                                   anchors: ["why", "questions"], drawn: ["why", "questions"])
        return board
    }

    private func answers(layer: String = "walk", probability: Double = 0.73,
                         same: Bool = true, wantsWalk: Double = 0.2) -> JevAnswers {
        var answers = DecideRulesTests.answers(kind: .respond, target: "picture")
        answers.skill = .init("learn", confidence: 1)
        answers.continuesSubject = .init(same ? "same" : "new", confidence: 0.99)
        answers.wantsWalk = wantsWalk
        answers.probabilities[JevAnswers.Key.skill.rawValue] = ["learn": 1]
        answers.probabilities[JevAnswers.Key.packLayer.rawValue] = [layer: probability, "none": 1 - probability]
        return answers
    }

    @Test("a question uses the existing record on both sides of the layer cut",
          arguments: ["A bounded stack", "Token buckets"])
    func pauseAndFinalKeepOneAnswer(subject: String) throws {
        let board = try board(subject: subject)
        let question = "Explain that change again and show the remaining items in order."
        let pause = DecideRulesTests.plan(question, answers(probability: 0.67), board: board, moment: .pause)
        let final = DecideRulesTests.plan(question, answers(probability: 0.73), board: board, previous: pause)
        for plan in [pause, final] {
            #expect(plan.voiceBudget == .full)
            #expect(plan.explanation == nil)
            #expect(plan.packWalk == board.packWalk)
            #expect(plan.actions.contains(.show(Address(surface: "sketch", part: "active"))))
            #expect(!plan.actions.contains { if case .draw = $0 { return true }; return false })
            #expect(!plan.pieces.contains { if case .whiteboard = $0.content { return true }; return false })
        }
    }

    @Test("explicit replay and theory/code layers keep their own owners")
    func requestedLayersAreNotSwallowed() throws {
        let board = try board(subject: "A held example")
        func rules(_ answers: JevAnswers) -> Decide.TurnRules {
            .init(turn: .init(id: UUID(), text: "Continue with this example.", by: .localPerson,
                              source: .speech, anchors: [], at: Date()),
                  answers: answers, board: board, t: .shipped, channels: .shipped,
                  source: .final, version: 1, previous: nil)
        }
        #expect(rules(answers(wantsWalk: 0.99)).answerHeldExampleQuestion() == nil)
        #expect(rules(answers(layer: "math", probability: 0.99)).answerHeldExampleQuestion() == nil)
        #expect(rules(answers(layer: "code", probability: 0.99)).answerHeldExampleQuestion() == nil)
        #expect(rules(answers(same: false)).answerHeldExampleQuestion() == nil)
        var newExample = answers()
        newExample.target = .init(JevAnswers.newIslandKey, confidence: 0.99)
        #expect(rules(newExample).answerHeldExampleQuestion() == nil)
        var newDrawing = answers()
        newDrawing.namedPlace = .init(.whiteboard, confidence: 0.99)
        newDrawing.namedFormat = .init(.diagram, confidence: 0.99)
        #expect(rules(newDrawing).answerHeldExampleQuestion() == nil)
    }
}
