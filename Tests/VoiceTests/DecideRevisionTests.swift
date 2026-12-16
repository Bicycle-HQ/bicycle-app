import Foundation
import Testing
@testable import Base

/// B1: the voice starts on the pause plan; the final plan revises only what is not spoken.
@Suite("Decide revision: pause plan, final plan")
struct DecideRevisionTests {

    typealias Plan = Decide.TurnPlan
    typealias R = DecideRulesTests

    static func plan(_ text: String, _ answers: JevAnswers?, board: Decide.BoardState = .empty,
                     moment: Decide.PlanSource = .pause, previous: Plan? = nil) -> Plan {
        R.plan(text, answers, board: board, moment: moment, previous: previous)
    }

    static let voiceOnly = plan("Explain the retry flow", R.answers(size: 0))
    static let island = plan("Explain the retry flow", R.answers(size: 3))
    static let work = plan("send an agent", R.answers(kind: .doWork, taskAction: .new, taskSpecified: 0.9,
                                                      needsWork: 0.9))
    static let stop = plan("Cancel", R.answers(kind: .control, control: .stop))
    static let accept = plan("Yes", R.answers(kind: .answerToOffer, accepts: 0.9),
                             board: .init(pendingOffer: R.sendOffer))
    static let silent = plan("Hmm", R.answers(kind: .noise))

    // MARK: - Revision

    @Test("a final plan that adds an island: the island starts, one follow-up line held on its root")
    func lateIsland() {
        let final = Self.plan("Explain the retry flow on an island", R.answers(size: 3), moment: .final,
                              previous: Self.voiceOnly)
        let revision = Decide.revise(pause: Self.voiceOnly, final: final)
        #expect(revision.added.map(\.id) == ["island:answer-12345678"])
        #expect(revision.actions == [.openIsland(R.at("answer-12345678"))])
        #expect(revision.followUp == Decide.FollowUp())
        // The voice never changes once started.
        #expect(revision.plan.voiceBudget == .full)
        #expect(revision.plan.pieces.filter(\.isSpoken) == Self.voiceOnly.pieces)
        #expect(revision.plan.version == 2)
    }

    @Test("a final plan that adds a drawing gets a follow-up held on the reserved element")
    func lateWhiteboard() {
        let final = Self.plan("sketch it", R.answers(place: .whiteboard), moment: .final)
        let revision = Decide.revise(pause: Self.voiceOnly, final: final)
        #expect(revision.added.map(\.channel) == ["whiteboard"])
        #expect(revision.followUp == Decide.FollowUp())
    }

    @Test("late work still opens, with one short line and no hold")
    func lateWork() {
        let revision = Decide.revise(pause: Self.voiceOnly, final: Self.work)
        #expect(revision.actions == [.dispatch(Decide.TaskRef(task: nil, action: .new, taskSpecified: 0.9))])
        #expect(revision.followUp == Decide.FollowUp())
        #expect(revision.plan.intent == .work(Decide.TaskRef(task: nil, action: .new, taskSpecified: 0.9)))
        #expect(revision.plan.voiceBudget == .full)
    }

    @Test("N2: a late control moves the cursor and the view, with no extra line")
    func lateControl() {
        let walk = Walk(root: R.overview, steps: [R.outline, R.flow])
        var board = Decide.BoardState()
        board.walks.push(walk, for: .localPerson)
        let final = Self.plan("Next.", R.answers(kind: .control, control: .next), board: board, moment: .final)
        let revision = Decide.revise(pause: Self.voiceOnly, final: final)
        #expect(revision.actions == [.show(R.outline)])
        #expect(revision.followUp == nil)
        #expect(revision.plan.intent == .control(.next, root: R.overview))
    }

    @Test("an island the final plan drops goes only if it has not been shown")
    func dropIsland() {
        let notShown = Decide.revise(pause: Self.island, final: Self.voiceOnly)
        #expect(notShown.dropped == ["island:answer-12345678"])
        #expect(notShown.followUp == nil)
        #expect(!notShown.plan.pieces.contains { $0.channel == "island" })
        let shown = Decide.revise(pause: Self.island, final: Self.voiceOnly, shown: ["island:answer-12345678"])
        #expect(shown.dropped.isEmpty)
        #expect(shown.plan.pieces.contains { $0.channel == "island" })
        // The voice keeps the budget it started with.
        #expect(notShown.plan.voiceBudget == .gistAndNudge)
    }

    @Test("the same plan twice changes nothing", arguments: [voiceOnly, island, silent])
    func sameChangesNothing(_ plan: Plan) {
        #expect(Decide.revise(pause: plan, final: plan).isNone)
    }

    @Test("a late offer or question is said as a follow-up line, and held with it")
    func lateFixedLines() {
        let final = Self.plan("look into it", R.answers(kind: .doWork, needsWork: 0.55), moment: .final)
        let revision = Decide.revise(pause: Self.voiceOnly, final: final)
        #expect(revision.followUp == Decide.FollowUp(line: Decide.Line.sendAgentOffer, offer: final.offer))
        #expect(revision.plan.offer == final.offer)
        let ask = Self.plan("dispatch an agent", R.answers(kind: .doWork, taskAction: .new, taskSpecified: 0.1,
                                                           needsWork: 0.9), moment: .final)
        #expect(Decide.revise(pause: Self.voiceOnly, final: ask).followUp?.line == Decide.Line.askTask)
    }

    @Test("a late stop stops speech as an action, with no extra line")
    func lateStop() {
        let revision = Decide.revise(pause: Self.voiceOnly, final: Self.stop)
        #expect(revision.actions == [.stopSpeaking])
        #expect(revision.followUp == nil)
        #expect(!revision.isNone)
    }

    @Test("pause amends the subject island, final opens a new island: amend withdrawn, island opened, one line")
    func amendWithdrawn() {
        let pause = Self.plan("compare them", R.answers(size: 3), board: R.islandBoard)
        #expect(pause.actions == [.amend(R.overview)])
        let final = Self.plan("compare them on a new island",
                              R.answers(target: JevAnswers.newIslandKey, place: .island, size: 3),
                              board: R.islandBoard, moment: .final)
        let revision = Decide.revise(pause: pause, final: final)
        #expect(revision.withdrawn == [.amend(R.overview)])
        #expect(revision.actions == [.openIsland(R.at("answer-12345678"))])
        // Pieces are told apart by address: the amend is dropped, the new island added, never confused.
        #expect(revision.dropped == ["island:I1"])
        #expect(revision.added.map(\.id) == ["island:answer-12345678"])
        #expect(revision.plan.pieces.map(\.id) == ["voice", "island:answer-12345678"])
        #expect(revision.followUp == Decide.FollowUp())
        // Shown already: kept, not withdrawn.
        #expect(Decide.revise(pause: pause, final: final, shown: ["island:I1"]).withdrawn.isEmpty)
    }

    @Test("a held pause plan ran nothing: the final plan's actions all run, even when the plans are equal")
    func heldPlanRunsWhole() {
        let revision = Decide.revise(pause: Self.work, final: Self.work)
        #expect(revision.actions == [.dispatch(Decide.TaskRef(task: nil, action: .new, taskSpecified: 0.9))])
        #expect(revision.plan == Self.work)
    }

    // MARK: - SpeculativePlan parity

    struct Situation: CustomTestStringConvertible, Sendable {
        let name: String
        let partial: String
        let final: String
        let speculative: Plan
        let accepted: Bool
        let needsFinalCheck: Bool
        let mayActEarly: Bool
        var testDescription: String { name }
    }

    static let situations: [Situation] = [
        Situation(name: "same words, plain answer: skip the check",
                  partial: "What does the paste handler do", final: "What does the paste handler do?",
                  speculative: voiceOnly, accepted: true, needsFinalCheck: false, mayActEarly: true),
        Situation(name: "last words name a place: checked",
                  partial: "Explain the retry flow", final: "Explain the retry flow on an island",
                  speculative: voiceOnly, accepted: true, needsFinalCheck: true, mayActEarly: true),
        Situation(name: "island confirmed",
                  partial: "Compare the three retry strategies", final: "Compare the three retry strategies for me",
                  speculative: island, accepted: true, needsFinalCheck: true, mayActEarly: true),
        Situation(name: "island not needed",
                  partial: "List the steps in the paste flow", final: "List the steps in the paste flow briefly",
                  speculative: island, accepted: true, needsFinalCheck: true, mayActEarly: true),
        Situation(name: "\"Cancel\" was the start of a question: nothing stopped early",
                  partial: "Cancel", final: "Cancel that, I meant the other question",
                  speculative: stop, accepted: false, needsFinalCheck: true, mayActEarly: false),
        Situation(name: "do_work waits for the final",
                  partial: "send an agent", final: "send an agent to find the image changes",
                  speculative: work, accepted: false, needsFinalCheck: true, mayActEarly: false),
        Situation(name: "a yes with a condition needs the final check",
                  partial: "Yes", final: "Yes, but start with the paste handler",
                  speculative: accept, accepted: false, needsFinalCheck: true, mayActEarly: false),
        Situation(name: "\"Can you\" is not accepted: wait",
                  partial: "Can you", final: "Can you send a background agent?",
                  speculative: voiceOnly, accepted: false, needsFinalCheck: true, mayActEarly: true),
        Situation(name: "\"Hmm\" heard as noise becomes a question",
                  partial: "Hmm", final: "Hmm, what about links?",
                  speculative: silent, accepted: true, needsFinalCheck: true, mayActEarly: false),
    ]

    @Test("the nine situations", arguments: situations)
    func situation(_ row: Situation) {
        #expect(Decide.acceptsPausePlan(partial: row.partial, final: row.final) == row.accepted)
        #expect(Decide.needsFinalCheck(partial: row.partial, final: row.final, plan: row.speculative)
                == row.needsFinalCheck)
        #expect(Decide.mayActEarly(row.speculative) == row.mayActEarly)
    }

    struct AcceptRow: CustomTestStringConvertible, Sendable {
        let partial: String
        let final: String
        let accepted: Bool
        var testDescription: String { "\(partial) -> \(final)" }
    }

    static let acceptRows: [AcceptRow] = [
        AcceptRow(partial: "explain the RETRY flow", final: "Explain the retry flow.", accepted: true),
        AcceptRow(partial: "Explain the retry", final: "Explain the retry flow and backoff", accepted: true),
        AcceptRow(partial: "Explain the retry", final: "Explain the retry flow, backoff and jitter", accepted: false),
        AcceptRow(partial: "Explain the ret", final: "Explain the retry flow", accepted: true),
        AcceptRow(partial: "Show the pasted image", final: "Show the copied image", accepted: false),
        AcceptRow(partial: "What is the retry flow", final: "Um, so what is the retry flow, like, really?",
                  accepted: true),
        AcceptRow(partial: "", final: "Explain it", accepted: true),
        AcceptRow(partial: "", final: "Explain the retry", accepted: true),
        AcceptRow(partial: "", final: "Explain the retry flow", accepted: false),
    ]

    @Test("accept: at most two content words added, none of substance dropped", arguments: acceptRows)
    func acceptsPausePlan(_ row: AcceptRow) {
        #expect(Decide.acceptsPausePlan(partial: row.partial, final: row.final) == row.accepted)
    }

    @Test("the check is skipped only for a spoken-only answer with no new content words")
    func finalCheckSkipOnlyForPlainVoice() {
        let same = ("Explain the retry flow", "explain the retry flow!")
        #expect(!Decide.needsFinalCheck(partial: same.0, final: same.1, plan: Self.voiceOnly))
        let whiteboard = Self.plan("sketch it", R.answers(place: .whiteboard))
        let unintelligible = Self.plan("mumble", R.answers(intelligible: 0.1))
        for plan in [Self.island, whiteboard, Self.work, Self.silent, Self.stop, Self.accept, unintelligible] {
            #expect(Decide.needsFinalCheck(partial: same.0, final: same.1, plan: plan), "\(plan.traceLine)")
        }
        #expect(Decide.needsFinalCheck(partial: "Explain the retry", final: "Explain the retry flow",
                                       plan: Self.voiceOnly))
        #expect(Decide.needsFinalCheck(partial: "Show the pasted image", final: "Show the image",
                                       plan: Self.voiceOnly))
    }

    @Test("only answers and looks run before the final transcript; asking again and offers wait")
    func onlyAnswersRunEarly() {
        #expect(Decide.mayActEarly(Self.voiceOnly))
        #expect(Decide.mayActEarly(Self.island))
        #expect(Decide.mayActEarly(R.plan("show me the diagram", R.answers(kind: .show, target: "P3"),
                                          board: R.islandBoard)))
        #expect(!Decide.mayActEarly(Self.work))
        #expect(!Decide.mayActEarly(Self.stop))
        #expect(!Decide.mayActEarly(Self.accept))
        #expect(!Decide.mayActEarly(Self.silent))
        #expect(!Decide.mayActEarly(Self.plan("mumble", R.answers(intelligible: 0.1))))
        #expect(!Decide.mayActEarly(Self.plan("look into it", R.answers(kind: .doWork, needsWork: 0.55))))
    }
}
