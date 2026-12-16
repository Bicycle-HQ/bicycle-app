import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

// The voice gets the asked half's changes or findings in order, each with its cue marker when on the board.

extension ReplyProcessor {

    /// What an agent changed or found is never guessed.
    static let noReportLine = "- No agent report is recorded on this board. If the person asks what an agent "
        + "changed or found, say nothing was recorded, and name no change or finding."

    static func measuredLines(_ measured: String) -> String {
        "- Measured by Bicycle in the folder the agent worked in: \(measured) Trust this over the agent's own words:"
            + " name as changed only the files listed here, and when it shows no change, say plainly that nothing"
            + " was changed. When the run ended without a final report, say so."
    }

    /// Comes last and overrides any line saying the context lacks the answer: the voice once denied a run that changed two files.
    static func latestRunLine(_ plan: Decide.TurnPlan, board: Decide.BoardState) -> String? {
        guard plan.report == nil, !plan.loopSpeaks, case .answer = plan.intent,
              let entry = board.reports.first, let measured = entry.measured else { return nil }
        return "- The latest agent run on this board" + (entry.failed ? " stopped before it finished" : " finished")
            + " (its line: “\(entry.notice)”). It is part of your context, not a note, and it overrides any line"
            + " above that says your context lacks the answer, for questions about this run. When the person asks"
            + " what the agent did or changed, or how to check it, answer from it and from the run's result in the"
            + " conversation.\n" + measuredLines(measured)
            + "\n- \"How do I check it?\" gets the check itself: the test command the run used (or the test file it"
            + " changed, with the command to run it) and what a pass shows. Never repeat the answer about what changed."
            // Code marks made the speech guard say "The command is some code".
            + " Say the command in words, never in code marks: name the tool and the test file it runs on." 
    }

    static func reportLines(_ asked: Decide.ReportAnswer) -> String {
        let entry = asked.entry
        let points = entry.points(asked.about)
        var lines = ["- The person asks about an agent's report. It said: “\(entry.notice)”. Answer only from "
            + "the report as listed here: name no change or finding it does not list, and give no reason it "
            + "does not give."]
        if let measured = entry.measured { lines.append(measuredLines(measured)) }
        let noun = asked.about == .changes ? "change" : "finding"
        guard !points.isEmpty else {
            if asked.about == .changes, entry.measured != nil {
                lines.append("- The agent's report lists no changes. Name the changes git shows above, if any.")
                return lines.joined(separator: "\n")
            }
            lines.append("- The report lists no \(noun)s. Say the agent recorded no \(noun)s.")
            return lines.joined(separator: "\n")
        }
        let listed = points.enumerated().map { index, point -> String in
            let marker = point.shown != nil ? "⟨hl:\(asked.cueKey(index))⟩ " : ""
            let place = point.shown != nil ? "" : " (not shown on the board; name it, the view does not move)"
            switch asked.about {
            case .changes:
                return "  \(index + 1). \(marker)\(point.name): \(point.text)\(place)"
            case .findings:
                let source = point.name.isEmpty ? "" : " Source: \(point.name)."
                return "  \(index + 1). \(marker)\(point.text)\(source)\(point.name.isEmpty ? "" : place)"
            }
        }
        lines.append((asked.about == .changes ? "- What it changed, in order, each with why:" : "- What it found, in order:")
            + "\n" + listed.joined(separator: "\n"))
        lines.append("- Go through the \(noun)s in this order, one or two sentences each"
            + (asked.about == .changes ? ": what changed and why." : ".")
            + " Write a \(noun)'s marker, when it has one, right before the words that name it. If the person "
            + "asks about one \(noun) only, talk about that one only. The word limit in your rules does not "
            + "apply to this reply.")
        return lines.joined(separator: "\n")
    }

    /// `nil` when none is on the board: no other table is read for such a plan.
    static func reportCueTable(_ plan: Decide.TurnPlan) -> CueTable? {
        guard let asked = plan.report else { return nil }
        let noun = asked.about == .changes ? "change" : "finding"
        let rows = asked.entry.points(asked.about).enumerated().compactMap { index, point -> CueTable.Row? in
            guard let shown = point.shown else { return nil }
            let name = point.name.isEmpty ? point.text : point.name
            return CueTable.Row(key: asked.cueKey(index), address: shown,
                                label: "\(noun) \"\(name.replacingOccurrences(of: "\"", with: "'"))\"")
        }
        return rows.isEmpty ? nil : CueTable(rows: rows, surface: .report)
    }
}
