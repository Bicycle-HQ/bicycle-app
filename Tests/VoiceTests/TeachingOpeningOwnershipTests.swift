import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Decide

@Suite(.serialized)
struct TeachingOpeningOwnershipTests {
    init() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills")
        PresentationSkillRegistry.shared.loadAtLaunch(builtInRoot: root,
            home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    func fresh(code: Bool = false) throws -> Decide.TurnPlan {
        let skill = try #require(PresentationSkillRegistry.shared.skill("learn"))
        let rules = Decide.TurnRules(turn: .init(id: UUID(), text: "Explain this idea."),
            answers: nil, board: .empty, t: .shipped, channels: .shipped,
            source: .final, version: 1, previous: nil)
        return rules.whiteboardWalk(skill, code: code)
    }

    @Test("a fresh teaching record owns its opening; code and existing examples keep their voice")
    func openingOwnership() throws {
        var plan = try fresh()
        #expect(ReplyProcessor.recordOwnsTeachingOpening(plan))
        #expect(!ReplyProcessor.recordOwnsTeachingOpening(try fresh(code: true)))
        let form = try #require(ExampleForm.parse([
            "things": [["id": "a", "label": "A"]],
            "steps": [["title": "Look", "do": [], "focus": ["a"], "say": "A stays."]]]))
        plan.packWalk?.record = try #require(form.lowered().record)
        #expect(!ReplyProcessor.recordOwnsTeachingOpening(plan))
        for id in ["read", "code-change", "architecture", "agent-run"] {
            var other = try fresh()
            other.authorSkill = id
            #expect(!ReplyProcessor.recordOwnsTeachingOpening(other))
        }
    }
}
