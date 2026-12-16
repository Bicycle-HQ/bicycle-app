import Foundation

/// Every spoken failure line: what happened and the next step. Codes, ids and error text stay in Activity and the trace.
public enum SpokenFailure {
    public static let rule = "If something failed, say what happened in plain words and offer the next step. "
        + "Never say exit codes, status numbers, ids, file paths, timestamps or error text."

    public static let agentStopped = "The agent stopped before finishing. Want me to try again?"

    /// A run that stopped without its report after changing files names the files (no paths).
    public static func agentStopped(changed measured: RunMeasurement?) -> String {
        guard let measured, measured.known, !measured.files.isEmpty else { return agentStopped }
        let names = measured.files.prefix(3).map { ($0.path as NSString).lastPathComponent }
        let more = measured.files.count > 3 ? " and \(measured.files.count - 3) more" : ""
        let listed = names.count == 1 ? names[0]
            : names.dropLast().joined(separator: ", ") + " and " + names.last! + more
        return "The agent stopped without a final report. It changed \(listed). Want me to check its work?"
    }
    public static let explanationStopped = "I couldn't finish that explanation. Want me to try again?"
    /// A presentation-skill island's background check stopped; fields already written stay. Names the unchecked plan fields.
    public static func deepCheckStopped(unchecked: [String], timedOut: Bool = false, kept: Bool = false) -> String {
        let lead = timedOut ? "The deeper check timed out before it finished."
            : "The deeper check stopped before it finished."
        let found = kept ? " What it found so far is on the board." : ""
        guard !unchecked.isEmpty else { return lead + found + " Want me to try again?" }
        let list = unchecked.count == 1 ? unchecked[0]
            : unchecked.dropLast().joined(separator: ", ") + " and " + unchecked[unchecked.count - 1]
        return lead + found + " It did not check the \(list). Want me to try again?"
    }
    public static let editFailed = "That change didn't go through. Try again, or type it."
}
