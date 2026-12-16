import Foundation
import Testing
@testable import Base
@testable import Decide

/// Web plan §4.1: the host's capabilities gate the plan.
@Suite("Decide: capability flags gate work, agent runs and project lookups")
struct DecideCapabilityTests {
    typealias R = DecideRulesTests

    static func board(_ flags: CapabilityFlags) -> Decide.BoardState {
        var board = Decide.BoardState.empty
        board.capabilities = flags
        return board
    }

    static func dispatches(_ plan: Decide.TurnPlan) -> Bool {
        if case .work = plan.intent { return true }
        return plan.actions.contains {
            switch $0 {
            case .dispatch, .send: true
            default: false
            }
        }
    }

    static let fixLogin = R.answers(kind: .doWork, taskAction: .new, taskSpecified: 0.9, needsWork: 0.9)

    @Test("'fix the login bug in my repo': the Mac dispatches; the web answers with the voice")
    func workIsAnswered() {
        let mac = R.plan("Fix the login bug in my repo.", Self.fixLogin, board: Self.board(.mac))
        #expect(Self.dispatches(mac), "the Mac is unchanged: \(mac.intent)")
        #expect(Decide.BoardState.empty.capabilities == .mac, "a board state the host did not set is the Mac's")

        let web = R.plan("Fix the login bug in my repo.", Self.fixLogin, board: Self.board(.webV1))
        #expect(!Self.dispatches(web), "\(web.intent) \(web.actions)")
        #expect(web.intent == .answer)
        #expect(web.agentRun == nil)
        #expect(web.pieces.contains { $0.content == .voice }, "the voice answers")
        #expect(Decide.missingCapability(web, .webV1) == nil)
    }

    @Test("'have an agent do X', unsure or unspecified: no dispatch, no offer to send one, on the web")
    func noOffersOnTheWeb() {
        let cases: [JevAnswers] = [
            R.answers(kind: .doWork, taskAction: .new, taskSpecified: 0.2, needsWork: 0.9),
            R.answers(kind: .respond, needsWork: 0.55),
            R.answers(kind: .doWork, taskAction: .new, taskSpecified: 0.9, needsWork: 0.9, explicit: 0.95),
        ]
        for answers in cases {
            let web = R.plan("Have an agent clean up the README.", answers, board: Self.board(.webV1))
            #expect(!Self.dispatches(web), "\(web.intent)")
            #expect(web.agentRun == nil)
            #expect(Decide.missingCapability(web, .webV1) == nil, "\(String(describing: web.offer?.kind))")
        }
    }

    @Test("the agent-run pack's pick never opens the loop on the web")
    func noAgentRunLoop() {
        var answers = Self.fixLogin
        answers.skill = .init("agent-run", confidence: 0.95)
        let web = R.plan("Have an agent fix the login bug.", answers, board: Self.board(.webV1))
        #expect(web.agentRun == nil)
        #expect(!Self.dispatches(web))
        // The readable answers drop the pick of the work-request pack only.
        var architecture = Self.fixLogin
        architecture.skill = .init("architecture", confidence: 0.9)
        #expect(Decide.readable(architecture, by: .webV1).skill?.value == "architecture")
        #expect(Decide.readable(Self.fixLogin, by: .webV1).turnKind?.value == .respond)
        #expect(Decide.readable(Self.fixLogin, by: .mac) == Self.fixLogin, "the Mac reads Jev as it answered")
    }
}
