import Foundation
import Testing
@testable import Base
@testable import Decide

@Suite(.serialized)
struct CompanionRecordHandoffTests {
    init() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills")
        PresentationSkillRegistry.shared.loadAtLaunch(
            builtInRoot: root, home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    private func record() throws -> ExampleRecord {
        let form = try #require(ExampleForm.parse([
            "things": [["id": "one", "label": "One"]],
            "holders": [["id": "active", "label": "Active", "holds": ["one"]]],
            "steps": [["title": "Remove", "do": [["op": "take", "thing": "one"]]]]
        ]))
        return try #require(form.lowered().record)
    }

    private func answers(same: Bool) -> JevAnswers {
        var answers = DecideRulesTests.answers(kind: .respond, target: "companion")
        answers.skill = .init("learn", confidence: 0.95)
        answers.continuesSubject = .init(same ? "same" : "new", confidence: 0.95)
        return answers
    }

    private func rules(board: Decide.BoardState, same: Bool = true) -> Decide.TurnRules {
        .init(turn: .init(id: UUID(), text: "Explain the reason again.", by: .localPerson,
                          source: .speech, anchors: [], at: Date()),
              answers: answers(same: same), board: board, t: .shipped, channels: .shipped,
              source: .final, version: 1, previous: nil)
    }

    @Test("the initial companion and a later amendment share the same scoped replay record")
    func laterAmendmentKeepsRecord() throws {
        let record = try record()
        var board = Decide.BoardState(places: [
            .init(key: "drawing", address: Address(surface: "sketch", part: "active"),
                  label: "Active", kind: .whiteboardElement)
        ])
        board.packWalk = .init(skill: "learn", subject: "A bounded collection", record: record,
                               focus: Address(surface: "sketch", part: "active"))
        let first = try #require(rules(board: board).companionLayerPlan())
        #expect(first.authorExampleRecord == record)
        board.skillIsland = .init(surface: "companion", skill: "learn", subject: "A bounded collection",
                                   anchors: ["in-words", "questions"], drawn: ["questions"])
        let nextRules = rules(board: board)
        let amendment = nextRules.sectionAmend(try #require(board.skillIsland), anchor: "in-words", says: nil)
        let next = nextRules.continuingExampleAnswer(amendment)
        #expect(next.authorExampleRecord == record)
        #expect(next.authorCompanionOf == "sketch")
        #expect(next.authorSections == ["in-words"])
        #expect(next.pieces.contains { $0.target?.surface == "companion" })
    }

    @Test("another topic or another held example cannot donate its record to the companion")
    func unrelatedRecordIsNotReused() throws {
        var board = Decide.BoardState()
        board.packWalk = .init(skill: "learn", subject: "Another topic", record: try record())
        let held = Decide.BoardState.SkillIsland(surface: "companion", skill: "learn", subject: "Original topic",
                                                 anchors: ["in-words"])
        board.skillIsland = held
        var nextRules = rules(board: board)
        let amendment = nextRules.sectionAmend(held, anchor: "in-words", says: nil)
        #expect(nextRules.continuingExampleAnswer(amendment).authorExampleRecord == nil)
        board.packWalk?.subject = "Original topic"
        nextRules = rules(board: board, same: false)
        #expect(nextRules.continuingExampleAnswer(amendment).authorExampleRecord == nil)
    }
}
