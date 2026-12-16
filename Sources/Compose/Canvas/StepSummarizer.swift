import Base
import Foundation
import RuntimeCore

/// Haiku turns a batch of raw agent steps into one plain sentence each plus a "found so far". Off the voice path; on failure the rule-made titles stay.
public enum StepSummarizer {

    public struct Result: Sendable, Equatable {
        public let titles: [String: String]
        public let foundSoFar: String?
    }

    static let system = """
    You describe what a coding agent is doing, for a person watching its progress. You get the agent's latest steps: each step's id, the command it ran, and the first lines of its output when it has finished. Some batches also include the agent's own words.

    For each step write one plain-English sentence, at most 14 words, saying what it did and, when its output is shown, what happened. Examples: "Copied the new logo and Info.plist into the app bundle." "The dev server answered 200 on port 5173." "Searched the sources for where the landing page title is set." Never name the shell, never quote a whole command, never use the words bash, shell or command.

    Then write "found_so_far": one or two sentences on what the agent has learned or done so far, from these steps. Plain statements; no speculation.

    Reply with one JSON object only: {"steps": {"<step id>": "<sentence>", ...}, "found_so_far": "<one or two sentences>"}
    """

    static func message(_ batch: WorkingDocumentBuilder.SummaryBatch, brief: String) -> String {
        var lines = ["The agent's task: \(brief.prefix(400))", ""]
        for step in batch.steps {
            lines.append("<step id=\"\(step.id)\">")
            lines.append("command: \(step.command)")
            if let output = step.output, !output.isEmpty {
                lines.append("output (first lines):")
                lines.append(output)
            } else {
                lines.append("output: still running")
            }
            lines.append("</step>")
        }
        if let said = batch.agentText {
            lines.append("")
            lines.append("<agent_words>\n\(said)\n</agent_words>")
        }
        return lines.joined(separator: "\n")
    }

    /// nil on any failure, traced.
    public static func haiku(_ batch: WorkingDocumentBuilder.SummaryBatch, brief: String) async -> Result? {
        #if os(WASI)
        // `HaikuJSONCall.call` sends through URLSession, which WASI lacks.
        Trace.line("step summary skipped reason=no direct model call on this host")
        return nil
        #else
        let started = Date()
        do {
            let data = try await HaikuJSONCall.call(system: system, user: message(batch, brief: brief),
                                                    maxTokens: 800, timeout: 15)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let titles = (object["steps"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            let found = (object["found_so_far"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            Trace.line("step summary model=haiku steps=\(batch.steps.count) titled=\(titles.count) ms=\(ms)")
            return Result(titles: titles, foundSoFar: found?.isEmpty == true ? nil : found)
        } catch {
            Trace.line("step summary skipped reason=\(error)")
            return nil
        }
        #endif
    }
}
