import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Decide

/// Board d62244a3: the architecture pack's opening turn planned its deep run (`dispatch:new:new`, `skill
/// deeper check deeper=always`), and the voice path dropped it, because the budget was not answer-and-check
/// and the pack has no `voice_deeper_check` line.
@Suite(.serialized)
struct PackDeepRunDispatchTests {

    init() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills", isDirectory: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("no-home-\(UUID().uuidString)")
        PresentationSkillRegistry.shared.loadAtLaunch(builtInRoot: root, home: home)
    }

    static func bare() -> Decide.TurnPlan {
        Decide.TurnPlan(intent: .answer, pieces: [], placement: .none, voiceBudget: .gistAndNudge,
                        source: .final, version: 1, actor: .localPerson)
    }

    static func isDispatch(_ action: Decide.Action) -> Bool {
        if case .dispatch = action { true } else { false }
    }

    @Test("the architecture pack's opening turn sends its deep run on the voice path")
    func architectureOpeningSendsDeepRun() {
        let plan = ArchitecturePackDecideTests.plan(
            "Can you give me a system overview?", ArchitecturePackDecideTests.answers(),
            ArchitecturePackDecideTests.board())
        #expect(plan.authorSkill == "architecture")
        #expect(plan.voiceBudget != .answerAndCheck)
        #expect(plan.actions.contains(where: Self.isDispatch))
        #expect(ReplyProcessor.sendsPackDeepRun(plan))
    }

    @Test("Learn and General are not always-deep packs; existing dispatch eligibility remains")
    func whenShortPacksUnchanged() {
        for skill in ["learn", "general"] {
            var plan = Self.bare()
            plan.authorSkill = skill
            plan.actions = [.dispatch(Decide.TaskRef(task: nil, action: .new))]
            #expect(!ReplyProcessor.sendsPackDeepRun(plan))
        }
    }

    @Test("a dispatch into an existing task is not a pack deep run")
    func existingTaskIsNotADeepRun() {
        var plan = Self.bare()
        plan.authorSkill = "architecture"
        plan.actions = [.dispatch(Decide.TaskRef(task: UUID(), action: .new))]
        #expect(!ReplyProcessor.sendsPackDeepRun(plan))
    }

    /// Board 880ce4b2's first turn, as Jev read it.
    static func doWorkAnswers(needsWork: Double) -> JevAnswers {
        var answers = ArchitecturePackDecideTests.answers()
        answers.turnKind = .init(.doWork, confidence: 0.56)
        answers.needsWork = needsWork
        return answers
    }

    @Test("an overview asked as do_work with low needs_work opens the pack and sends its deep run")
    func doWorkOverviewOpensPack() {
        let plan = ArchitecturePackDecideTests.plan(
            "Can we do a system architect overview?", Self.doWorkAnswers(needsWork: 0.29),
            ArchitecturePackDecideTests.board())
        #expect(plan.authorSkill == "architecture")
        #expect(plan.planNotes.contains { $0.contains("codebase pack") })
    }

    @Test("a skill deeper check names its pack on the plan, so the voice path sends the run")
    func deeperCheckSetsAuthorSkill() {
        var bare = Self.bare()
        bare.pieces = ArchitecturePackDecideTests.plan(
            "Can you give me a system overview?", ArchitecturePackDecideTests.answers(),
            ArchitecturePackDecideTests.board()).pieces
        let rules = ArchitecturePackDecideTests.rules(
            "Can we do a system overview?", ArchitecturePackDecideTests.answers(), ArchitecturePackDecideTests.board())
        let checked = rules.withPackDeepWork(bare)
        #expect(checked.authorSkill == "architecture")
    }

    @Test("an overview read as do_work with needs_work over the offer cut still opens the pack, not a plain lookup")
    func doWorkOverOfferCutOpensPack() {
        let plan = ArchitecturePackDecideTests.plan(
            "I want to understand the code base. Can we do a system design?", Self.doWorkAnswers(needsWork: 0.44),
            ArchitecturePackDecideTests.board())
        #expect(plan.planNotes.contains { $0.contains("codebase pack") })
        #expect(plan.authorSkill == "architecture")
    }
}
