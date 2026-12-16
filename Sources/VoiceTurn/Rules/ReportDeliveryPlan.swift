import Base
import Foundation

/// Typed-lane lines go to a transcript, never to the decider; their consent question is still opened.
public enum ReportDeliveryPlan {
    public enum Step: Equatable {
        case announceLookup
        case announceLookupFailure
        case announceAuthoring(line: String?)
        case speakHeldSummary
        case announceAuthoringFailure
        case report(Decide.Report)
        case consent(Decide.ConsentRequest, task: UUID?)
    }

    public enum DeciderStep: Equatable {
        case event(Decide.Report, Decide.NoticeKind)
        case consent(Decide.ConsentRequest, task: UUID?)
    }

    /// Nothing when the report answers a condition the person put on a yes (the consent flow used it).
    public static func toDecider(_ report: Decide.Report, conditionChecked: Bool) -> [DeciderStep] {
        if conditionChecked { return [] }
        let kind: Decide.NoticeKind = report.outcome == .failed ? .agentFailed : .agentFinished
        return [.event(report, kind)] + consent(of: report).map { .consent($0.0, task: $0.1) }
    }

    /// `line` is nil when held for an authoring job; the answer still joins the history.
    public static func lookupAnswered(typed: Bool, report: Decide.Report, line: String?) -> [Step] {
        if typed {
            // Held for an authoring job, the question is asked when it lands.
            return [.announceLookup] + (line != nil ? consentSteps(of: report) : [])
        }
        guard let line else { return [.announceLookup] }
        var spoken = report
        spoken.notice = line
        return [.announceLookup, .report(spoken)]
    }

    public static func lookupFailed(typed: Bool, report: Decide.Report) -> [Step] {
        typed ? [.announceLookupFailure] : [.report(report)]
    }

    /// `line` is nil for a silent landing.
    public static func authoringLanded(line: String?, held: (report: Decide.Report, typed: Bool)?) -> [Step] {
        guard let line, held?.typed != true else {
            // Typed jobs and silent landings release the job's typed entry and say nothing aloud.
            return [.announceAuthoring(line: line)] + (held.map { consentSteps(of: $0.report) } ?? [])
        }
        var report = held?.report ?? Decide.Report(task: nil, notice: line)
        report.notice = line
        return [.announceAuthoring(line: nil), .report(report)]
    }

    public static func heldSummary(_ sentence: String, held: (report: Decide.Report, typed: Bool)?) -> [Step] {
        if held?.typed == true { return [.speakHeldSummary] }
        var report = held?.report ?? Decide.Report(task: nil, notice: sentence)
        report.notice = sentence
        return [.report(report)]
    }

    /// `failure` is built only when the report is sent.
    public static func authoringFailed(held: (report: Decide.Report, typed: Bool)?,
                                        failure: (UUID?) -> Decide.Report) -> [Step] {
        if held?.typed == true { return [.announceAuthoringFailure] }
        return [.report(failure(held?.report.task))]
    }

    private static func consent(of report: Decide.Report) -> [(Decide.ConsentRequest, UUID?)] {
        guard let consent = report.consent else { return [] }
        return [(consent, report.task)]
    }

    private static func consentSteps(of report: Decide.Report) -> [Step] {
        consent(of: report).map { .consent($0.0, task: $0.1) }
    }
}
