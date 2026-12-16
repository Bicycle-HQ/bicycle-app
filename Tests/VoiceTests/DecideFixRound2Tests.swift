import Foundation
import Testing
@testable import Base

/// Stop rules, the work-word rule, the final-check skip, and a retargeted announced island.
@Suite("Decide fix round 2: stop, work words, final check")
struct DecideFixRound2Tests {

    typealias R = DecideRulesTests

    static let t1 = UUID(uuidString: "00000000-0000-0000-0000-0000000000b1")!
    static let t2 = UUID(uuidString: "00000000-0000-0000-0000-0000000000b2")!

    static func board(tasks: Int, speaking: Bool) -> Decide.BoardState {
        var board = Decide.BoardState(openTasks: [
            .init(id: t1, key: "T1", brief: "fix the paste guard"),
            .init(id: t2, key: "T2", brief: "write the release notes"),
        ].prefix(tasks).map { $0 })
        board.speaking = speaking
        return board
    }

    static func cancels(_ plan: Decide.TurnPlan) -> Bool {
        plan.actions.contains { if case let .send(ref) = $0 { ref.action == .stop || ref.action == .cancel } else { false } }
    }

    @Test("M1: a generic stop cancels the one running task only while Canvas is not speaking")
    func genericStop() {
        let stop = R.answers(kind: .control, control: .stop)
        #expect(Self.cancels(R.plan("stop", stop, board: Self.board(tasks: 1, speaking: false))))
        #expect(!Self.cancels(R.plan("stop", stop, board: Self.board(tasks: 1, speaking: true))))
        #expect(!Self.cancels(R.plan("stop", stop, board: Self.board(tasks: 2, speaking: false))),
                "with two tasks a bare stop names neither")
        #expect(!Self.cancels(R.plan("hold on", R.answers(kind: .control, control: nil),
                                     board: Self.board(tasks: 1, speaking: false))),
                "no stop word: speech stops, the task runs")
    }

    @Test("M1: Jev's stop on a named task cancels it even while speaking")
    func jevStopCancels() {
        let stop = R.answers(kind: .control, control: .stop, openTask: "T2", taskAction: .stop)
        let plan = R.plan("stop the release notes", stop, board: Self.board(tasks: 2, speaking: true))
        #expect(plan.actions.contains(.send(.init(task: Self.t2, action: .stop))))
    }

    @Test("M3: the final check is skipped only when the final transcript is the pause transcript")
    func finalCheckSkip() {
        let plan = R.plan("could you fix the login bug", R.answers(size: 0), moment: .pause)
        #expect(Decide.needsFinalCheck(partial: "could you fix the login bug", final: "how would you fix the login bug",
                                       plan: plan))
        #expect(!Decide.needsFinalCheck(partial: "Could you fix the login bug", final: "could you fix the login bug?",
                                        plan: plan))
    }
}
