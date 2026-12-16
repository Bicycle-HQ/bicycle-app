import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Stage

/// Board 83b151f2: the voice said "the walk is playing" while the deep run was still writing it.
@Suite(.serialized)
struct WalkWaitsForDeepRunTests {

    init() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills", isDirectory: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("no-home-\(UUID().uuidString)")
        PresentationSkillRegistry.shared.loadAtLaunch(builtInRoot: root, home: home)
    }

    @Test("a walk the deep run still writes is coming; once written it is not")
    func walkStillComingFollowsTheField() throws {
        let skill = try #require(PresentationSkillRegistry.shared.skill("architecture"))
        let subject = "answer-wait-\(UUID().uuidString.prefix(6))"
        let island = "answer-island-\(UUID().uuidString.prefix(6))"
        _ = GeneralPlanStore.shared.open(subject: subject, board: UUID(), skill: skill, mode: .island)
        GeneralPlanStore.shared.bind(subject: subject, island: island)
        #expect(!LoopNarrator.walkStillComing(islands: [island], anchor: "walk"), "no run claimed it yet")
        GeneralPlanStore.shared.claim(subject: subject, run: UUID())
        #expect(LoopNarrator.walkStillComing(islands: [island], anchor: "walk"))
        _ = GeneralPlanStore.shared.mergeDeep(subject: subject, field: "walk",
                                              value: ["action": "a turn", "frames": [["lights": "a", "caption": "One."]]])
        #expect(!LoopNarrator.walkStillComing(islands: [island], anchor: "walk"))
    }

    final class Calls: Sendable { let stopped = Mutex<[String]>([]) }

    static func plan(walks: Bool = false, newIsland: Bool = false, dispatch: Bool = false) -> Decide.TurnPlan {
        var plan = Decide.TurnPlan(intent: .answer, pieces: [], placement: .none, voiceBudget: .gistAndNudge,
                                   source: .final, version: 1, actor: .localPerson)
        if walks { plan.skillSection = Decide.SkillSection(island: "answer-arch", anchor: "walk", walksLoop: true) }
        if newIsland { plan.pieces = [Decide.Piece(id: "p1", channel: "island", content: .island(request: "x"))] }
        if dispatch { plan.actions = [.dispatch(Decide.TaskRef(task: nil, action: .new))] }
        return plan
    }

    @Test("a later turn that opens a new island or new work drops a walk still waiting; a question keeps it")
    func movingOnDropsTheWaitingWalk() async {
        let calls = Calls()
        let staging = AppPlanStaging(walks: WalkStore(), loopWalker: { _ in true },
                                     walkStopper: { reason in calls.stopped.withLock { $0.append(reason) } },
                                     show: { _ in true })
        _ = await staging.stage(Self.plan(walks: true), turn: UUID())
        _ = await staging.stage(Self.plan(), turn: UUID())
        #expect(calls.stopped.withLock { $0 }.isEmpty, "a question about the island keeps the walk")
        _ = await staging.stage(Self.plan(newIsland: true), turn: UUID())
        #expect(calls.stopped.withLock { $0 } == [LoopNarrator.supersededWalkReason])
    }

    @Test("the pack's voice goals never state a walk or a map as there before it is")
    func voiceGoalsAreConditional() throws {
        let goals = try #require(PresentationSkillRegistry.shared.skill("architecture")).voiceGoals
        #expect(!goals.contains("The map of the layers is on the sketch. The view"))
        #expect(goals.contains("Never say that a walk is playing"))
        #expect(goals.contains("only after the map milestone landed"))
    }
}
