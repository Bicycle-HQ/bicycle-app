import Foundation
import Testing
@testable import Base
@testable import Decide

/// B2: the Decide fixes from the B1 re-review (A–I).
@Suite("Decide fix round: ids, held requests, looks, walks, recall")
struct DecideFixRoundTests {

    typealias R = DecideRulesTests

    @Test("A: piece ids name their address, so two islands in one revision are told apart")
    func uniquePieceIDs() {
        let amend = R.plan("compare them", R.answers(size: 3), board: R.islandBoard, moment: .pause)
        #expect(amend.pieces.map(\.id) == ["voice", "island:I1"])
        let drawing = R.plan("sketch it", R.answers(place: .whiteboard))
        #expect(drawing.pieces.map(\.id) == ["voice", "drawing:sketch-12345678#w-12345678"])
        let process = R.plan("how does BFS work", R.answers(size: 3, shape: .process))
        #expect(Set(process.pieces.map(\.id)).count == process.pieces.count)
    }

    @Test("C: after 'What should the agent look into?', a reply that states the task is sent")
    func heldAskTaskDispatches() {
        let board = Decide.BoardState(pendingOffer: Decide.Offer(asked: Decide.Line.askTask,
                                                                 kind: .askTask(brief: "dispatch an agent")))
        let plan = R.plan("the auth flow", R.answers(kind: .respond, taskSpecified: 0.9, needsWork: 0.1),
                          board: board)
        guard case let .dispatch(ref)? = plan.actions.first else {
            Issue.record("expected a dispatch, got \(plan.actions)")
            return
        }
        #expect(ref.brief == "dispatch an agent\n\nThe person then said what it should do: the auth flow")
    }

    @Test("D: look words with only a selection, or that ask for an answer, are not a show", arguments: [
        "show me how this works", "show me a diagram of this", "coming back to the question, why is this slow",
    ])
    func lookWordsNeedANamedPlace(_ text: String) {
        let plan = R.plan(text, R.answers(kind: .respond, size: 3), board: R.islandBoard, anchors: [R.flow])
        if case .show = plan.intent { Issue.record("\(text) became a show") }
        #expect(!plan.actions.contains(.show(R.flow)) || plan.placement != .none)
        #expect(!Decide.asksToLook("show me how this works"))
        #expect(!Decide.asksToLook("coming back to the question, why is this slow"))
        #expect(Decide.asksToLook("show me the diagram"))
    }

    @Test("F: on the pass after a recall, an unanswered explicit ask is not explicit: the turn is answered")
    func recallNeverAuthorizesWork() {
        let plan = R.plan("why did it fail", R.answers(needsWork: 0.9, coverage: .insufficient), moment: .recall)
        #expect(!plan.actions.contains { if case .dispatch = $0 { true } else { false } })
        #expect(plan.offer == nil)
        #expect(plan.intent == .answer)
    }

    @Test("G: a walk the pause plan started and the final plan drops is withdrawn")
    func walkWithdrawn() {
        let pause = R.plan("how does BFS work", R.answers(size: 3, shape: .process), moment: .pause)
        #expect(pause.walk != nil)
        let final = R.plan("how does BFS work", R.answers(size: 0), moment: .final, previous: pause)
        let revision = Decide.revise(pause: pause, final: final)
        #expect(revision.walkWithdrawn == pause.walk)
        #expect(revision.walkAdded == nil)
        let added = Decide.revise(pause: final, final: pause)
        #expect(added.walkAdded == pause.walk)
    }

    @Test("H: the same turn id gives the pause and final plans the same reserved addresses")
    func sameTurnSameReserved() {
        let pause = R.plan("explain it", R.answers(size: 3), moment: .pause)
        let final = R.plan("explain it", R.answers(size: 3), moment: .final, previous: pause)
        #expect(pause.actions == final.actions)
        #expect(Decide.revise(pause: pause, final: final).actions.isEmpty)
    }

    @Test("I: the word rules Decide reads live on the Decide side, unchanged")
    func wordsMoved() {
        #expect(Decide.Words.namesAStop("never mind that"))
        #expect(!Decide.Words.namesAStop("keep going"))
        #expect(Decide.Words.isGenericStop("stop that"))
        #expect(Decide.Words.isPlainYes("Yes, go ahead."))
        #expect(Decide.Words.backgroundRouteFields(in: "use codex")[VoiceTool.backgroundHarnessKey] == "codex")
    }
}
