import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import VoiceTurn

// VOI-232 fix round: `ReportDelivery`'s lane rules as a pure plan in
// VoiceTurn. `ReportDelivery` (CanvasAssembly) runs the steps in order.

@Suite("ReportDeliveryPlan — what a finished run or island tells the person")
struct ReportDeliveryPlanTests {
    private let task = UUID()
    private var consent: Decide.ConsentRequest {
        Decide.ConsentRequest(effect: .other("send the email"), question: "Send it?")
    }

    @Test("a typed answer goes to its transcript; its consent question is asked only when it is not held")
    func typedAnswer() {
        let report = Decide.Report(task: task, notice: "n", consent: consent)
        #expect(ReportDeliveryPlan.lookupAnswered(typed: true, report: report, line: "line")
                == [.announceLookup, .consent(consent, task: task)])
        #expect(ReportDeliveryPlan.lookupAnswered(typed: true, report: report, line: nil)
                == [.announceLookup])
    }

    @Test("a spoken answer joins the history unspoken; its line is the report's notice, and a held one sends nothing")
    func spokenAnswer() {
        let report = Decide.Report(task: task, notice: "n")
        var spoken = report
        spoken.notice = "line"
        #expect(ReportDeliveryPlan.lookupAnswered(typed: false, report: report, line: "line")
                == [.announceLookup, .report(spoken)])
        #expect(ReportDeliveryPlan.lookupAnswered(typed: false, report: report, line: nil)
                == [.announceLookup])
    }

    @Test("to the decider: a failed run is agentFailed, then its consent; an answered condition sends nothing")
    func toDecider() {
        let failed = Decide.Report(task: task, notice: "n", outcome: .failed, consent: consent)
        #expect(ReportDeliveryPlan.toDecider(failed, conditionChecked: false)
                == [.event(failed, .agentFailed), .consent(consent, task: task)])
        let finished = Decide.Report(task: task, notice: "n")
        #expect(ReportDeliveryPlan.toDecider(finished, conditionChecked: false) == [.event(finished, .agentFinished)])
        #expect(ReportDeliveryPlan.toDecider(failed, conditionChecked: true).isEmpty)
    }

    @Test("a failure: typed to the transcript, spoken to the decider")
    func failure() {
        let report = Decide.Report(task: task, notice: "failed", outcome: .failed)
        #expect(ReportDeliveryPlan.lookupFailed(typed: true, report: report) == [.announceLookupFailure])
        #expect(ReportDeliveryPlan.lookupFailed(typed: false, report: report) == [.report(report)])
    }

    @Test("a landed island: a held spoken report goes with the island's line; typed or silent takes the old path")
    func authoringLanded() {
        let held = Decide.Report(task: task, notice: "held", consent: consent)
        var sent = held
        sent.notice = "Here it is."
        #expect(ReportDeliveryPlan.authoringLanded(line: "Here it is.", held: (held, false))
                == [.announceAuthoring(line: nil), .report(sent)])
        #expect(ReportDeliveryPlan.authoringLanded(line: "Here it is.", held: (held, true))
                == [.announceAuthoring(line: "Here it is."), .consent(consent, task: task)])
        #expect(ReportDeliveryPlan.authoringLanded(line: nil, held: nil) == [.announceAuthoring(line: nil)])
        #expect(ReportDeliveryPlan.authoringLanded(line: "Done.", held: nil)
                == [.announceAuthoring(line: nil), .report(Decide.Report(task: nil, notice: "Done."))])
    }

    @Test("a held summary and an authoring failure: typed to the transcript, else to the decider")
    func heldSummaryAndFailure() {
        let held = Decide.Report(task: task, notice: "held")
        var summary = held
        summary.notice = "The summary."
        #expect(ReportDeliveryPlan.heldSummary("The summary.", held: (held, true)) == [.speakHeldSummary])
        #expect(ReportDeliveryPlan.heldSummary("The summary.", held: (held, false)) == [.report(summary)])
        #expect(ReportDeliveryPlan.authoringFailed(held: (held, true)) { _ in Issue.record("built"); return held }
                == [.announceAuthoringFailure])
        let failure = ReportDeliveryPlan.authoringFailed(held: (held, false)) { task in
            Decide.Report(task: task, notice: "refused", outcome: .failed)
        }
        #expect(failure == [.report(Decide.Report(task: task, notice: "refused", outcome: .failed))])
    }
}
