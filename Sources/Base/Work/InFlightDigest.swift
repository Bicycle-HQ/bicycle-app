import Foundation

/// Prompt block, below the cache boundary because it changes every turn. Lines are never clipped.
public enum InFlightDigest {
    public static let answeredWindow: TimeInterval = WorkRun.answeredWindow

    /// `nil` when there is nothing, so the prompt carries no empty heading.
    public static func summary(
        lookups: [WorkRun], dispatches: [PendingDispatch], now: Date
    ) -> String? {
        var lines: [String] = []

        // In-flight first: the block answers "what is still running".
        for run in lookups where run.state == .running {
            lines.append(line(run, "running \(elapsed(now.timeIntervalSince(run.startedAt)))"))
        }
        for run in lookups where run.state == .queued {
            lines.append(line(run, "queued"))
        }
        for dispatch in dispatches {
            lines.append("dispatch \(dispatch.token), work sent \(elapsed(now.timeIntervalSince(dispatch.dispatchedAt))) ago, "
                         + "not finished: " + oneLine(dispatch.taskStatement))
        }
        for run in lookups {
            guard case .answered = run.state, let finishedAt = run.finishedAt else { continue }
            let age = now.timeIntervalSince(finishedAt)
            guard age <= answeredWindow else { continue }
            lines.append(line(run, "answered \(elapsed(age)) ago"))
        }

        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func line(_ run: WorkRun, _ state: String) -> String {
        "task \(run.taskID.uuidString.lowercased()), \(label(run.verb)), \(state): "
            + oneLine(run.result.name)
    }

    private static func label(_ verb: LookupVerb) -> String {
        "send_to_session (\(HarnessRoster.current.displayName(for: verb)))"
    }

    private static func elapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        let rest = total % 60
        return rest == 0 ? "\(minutes)m" : "\(minutes)m \(rest)s"
    }

    /// Newlines would break the one-line-per-run shape.
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
