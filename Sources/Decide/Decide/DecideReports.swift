import Foundation
import Base

// Answers "what did it change and why" from the board's latest agent reports: one voice piece per
// change, a cue moving the view to each.

extension Decide.ReportEntry {

    public static func entries(_ reports: [Decide.Report],
                               claimAddress: (String) -> Address?,
                               resolve: (Address) -> (address: Address, shown: Address?, name: String))
        -> [Decide.ReportEntry] {
        reports.prefix(Decide.maxReports).enumerated().map { index, report in
            let changes = report.changes.map { change -> Point in
                let resolved = resolve(change.address)
                return Point(text: change.why, name: resolved.name, address: resolved.address,
                             shown: resolved.shown)
            }
            let findings = report.claims.map { claim -> Point in
                guard let source = claim.source, let address = claimAddress(source) else {
                    return Point(text: claim.text, name: "", address: nil, shown: nil)
                }
                let resolved = resolve(address)
                return Point(text: claim.text, name: source, address: resolved.address, shown: resolved.shown)
            }
            var entry = Decide.ReportEntry(key: "report-\(index + 1)", task: report.task, notice: report.notice,
                                           failed: report.outcome == .failed, changes: changes, findings: findings)
            entry.measured = report.measured
            return entry
        }
    }
}

extension Decide.BoardState {

    public func report(optionKey key: String) -> Decide.ReportAnswer? {
        for entry in reports {
            for about in [Decide.ReportEntry.About.changes, .findings]
            where Self.sameKey(entry.optionKey(about), key) {
                return Decide.ReportAnswer(entry: entry, about: about)
            }
        }
        return nil
    }

    public var reportOptions: [JevAnswers.Option] {
        reports.flatMap { entry in
            [Decide.ReportEntry.About.changes, .findings].map {
                JevAnswers.Option(key: entry.optionKey($0), label: entry.optionLabel($0))
            }
        }
    }
}

extension Decide.TurnRules {

    /// Built for `which_action` report_answer, which already said the turn is about a report.
    func reportAnswer() -> Decide.TurnPlan? {
        guard !board.reports.isEmpty, let answers else { return nil }
        var keys = [choice(answers.thingOnBoard), choice(answers.target)].compactMap { $0 }
        if let subject = answers.walkSubject, subject.confidence >= t.walkSubjectCut { keys.append(subject.value) }
        guard let asked = keys.lazy.compactMap({ board.report(optionKey: $0) }).first else { return nil }
        return reportPlan(asked)
    }

    /// A report with no changes or findings gets one voice piece that says so.
    func reportPlan(_ asked: Decide.ReportAnswer) -> Decide.TurnPlan {
        let kind = asked.about == .changes ? "change" : "finding"
        var pieces = asked.entry.points(asked.about).enumerated().map { index, point in
            Decide.Piece(id: "\(kind):\(index + 1)", channel: voiceChannel, content: .voice,
                         target: point.shown ?? point.address)
        }
        if pieces.isEmpty { pieces = [Decide.Piece(id: "voice", channel: voiceChannel, content: .voice)] }
        var plan = plan(.answer, pieces: pieces, budget: .full)
        plan.grounding = .covered
        plan.specificUncovered = false
        plan.report = asked
        return plan
    }
}
