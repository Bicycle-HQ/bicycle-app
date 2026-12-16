import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Stage

/// Board 71864658: "That would be great" got a pause plan that walked the architecture island (wants_walk
/// 0.61) and a final plan that showed the Decide layer with no walk.
struct SupersededWalkTests {

    final class Calls: Sendable {
        let walked = Mutex<Int>(0)
        let stopped = Mutex<[String]>([])
    }

    static func staging(_ calls: Calls) -> AppPlanStaging {
        AppPlanStaging(walks: WalkStore(),
                       loopWalker: { _ in calls.walked.withLock { $0 += 1 }; return true },
                       walkStopper: { reason in calls.stopped.withLock { $0.append(reason) } },
                       show: { _ in true })
    }

    static func plan(version: Int, walks: Bool) -> Decide.TurnPlan {
        var plan = Decide.TurnPlan(intent: .answer, pieces: [], placement: .none, voiceBudget: .gistAndNudge,
                                   source: version == 1 ? .pause : .final, version: version, actor: .localPerson)
        if walks { plan.skillSection = Decide.SkillSection(island: "answer-arch", anchor: "walk", walksLoop: true) }
        return plan
    }

    @Test("a final plan that no longer walks drops the walk its pause plan queued")
    func finalPlanDropsQueuedWalk() async {
        let calls = Calls()
        let staging = Self.staging(calls)
        let turn = UUID()
        _ = await staging.stage(Self.plan(version: 1, walks: true), turn: turn)
        _ = await staging.stage(Self.plan(version: 2, walks: false), turn: turn)
        #expect(calls.walked.withLock { $0 } == 1)
        #expect(calls.stopped.withLock { $0 } == [LoopNarrator.supersededWalkReason])
    }

    @Test("a final plan that still walks keeps the walk and starts it once")
    func finalPlanThatWalksKeepsIt() async {
        let calls = Calls()
        let staging = Self.staging(calls)
        let turn = UUID()
        _ = await staging.stage(Self.plan(version: 1, walks: true), turn: turn)
        _ = await staging.stage(Self.plan(version: 2, walks: true), turn: turn)
        #expect(calls.walked.withLock { $0 } == 1)
        #expect(calls.stopped.withLock { $0 }.isEmpty)
    }

    @Test("a later turn that does not walk leaves an earlier turn's walk alone")
    func otherTurnLeavesWalk() async {
        let calls = Calls()
        let staging = Self.staging(calls)
        _ = await staging.stage(Self.plan(version: 1, walks: true), turn: UUID())
        _ = await staging.stage(Self.plan(version: 1, walks: false), turn: UUID())
        #expect(calls.stopped.withLock { $0 }.isEmpty)
    }
}
