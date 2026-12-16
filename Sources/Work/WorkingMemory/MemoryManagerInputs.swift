import Base
import Runtime
import KnowledgeBase
import Foundation

/// Six capped sections. The conversation and agent history keep their newest text; jobs, board and project keep their start.
/// Several jobs share the job cap equally. Empty sections are omitted. Output is deterministic.
public struct MemoryManagerInputs: Sendable, Equatable {

    public enum Cap {
        public static let jobs = 40_000
        public static let conversation = 30_000
        public static let agentHistory = 60_000
        public static let board = 10_000
        public static let project = 15_000
    }

    public enum Title {
        public static let currentMemory = "CURRENT KNOWLEDGE BASE (L1)"
        public static let jobs = "FINISHED JOBS"
        public static let conversation = "VOICE CONVERSATION"
        public static let agentHistory = "AGENT SESSION HISTORY"
        public static let board = "BOARD"
        public static let project = "PROJECT FILES"
    }

    public struct Section: Sendable, Equatable {
        public let title: String
        public let body: String
    }

    public var currentMemory: String
    /// Several jobs when the previous run on the board was out.
    public var jobs: [BackgroundJobResult]
    public var conversation: String
    public var agentHistory: String
    public var board: String
    public var project: String

    public init(currentMemory: String, jobs: [BackgroundJobResult], conversation: String,
                agentHistory: String, board: String, project: String) {
        self.currentMemory = currentMemory
        self.jobs = jobs
        self.conversation = conversation
        self.agentHistory = agentHistory
        self.board = board
        self.project = project
    }

    public func sections() -> [Section] {
        var jobsBody = ""
        if !jobs.isEmpty {
            let share = Cap.jobs / jobs.count - Self.jobSeparator.count
            jobsBody = jobs.map { Self.keepingStart(Self.jobText($0), cap: share) }
                .joined(separator: Self.jobSeparator)
        }

        let candidates: [(String, String)] = [
            (Title.currentMemory, currentMemory),
            (Title.jobs, jobsBody),
            (Title.conversation, Self.keepingNewest(conversation, cap: Cap.conversation)),
            (Title.agentHistory, Self.keepingNewest(agentHistory, cap: Cap.agentHistory)),
            (Title.board, Self.keepingStart(board, cap: Cap.board)),
            (Title.project, Self.keepingStart(project, cap: Cap.project)),
        ]
        return candidates.compactMap { title, body in
            let body = Self.trimmingTrailingNewlines(body)
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return Section(title: title, body: body)
        }
    }

    public func render() -> String {
        sections().map { "# \($0.title)\n\($0.body)" }.joined(separator: "\n\n")
    }

    private static let jobSeparator = "\n\n"

    // MARK: - Section text

    public static func conversationText(summary: String?, turns: [ConversationMessage]) -> String {
        var parts: [String] = []
        if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            parts.append("Summary of the conversation so far:\n\(summary)")
        }
        if !turns.isEmpty {
            parts.append(turns.map { turn in
                "\(turn.role == .user ? "Person" : turn.role == .context ? "Bicycle note" : "Voice agent"): \(turn.text)"
            }.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    public static func jobText(_ job: BackgroundJobResult) -> String {
        var lines: [String] = []
        switch job.content {
        case let .dispatch(digest, _):
            lines.append("## Dispatched job \(job.jobID), finished \(timestamp(job.finishedAt))")
            appendLine("Brief", job.brief, to: &lines)
            lines.append("Status: \(digest.completionStatus.rawValue), \(digest.verificationStatus.rawValue)")
            appendLine("Summary", digest.summary, to: &lines)
            appendList("Changes", digest.changes, to: &lines)
            appendLine("Verification", digest.verification, to: &lines)
            appendList("Evidence", digest.evidence, to: &lines)
            appendList("Evidence not verified", digest.evidenceUnverified, to: &lines)
            appendList("Next steps", digest.nextSteps, to: &lines)
            appendList("Blockers", digest.blockers, to: &lines)

        case let .typed(message):
            lines.append("## Typed turn \(job.jobID), finished \(timestamp(job.finishedAt))")
            appendLine("The agent's reply", message, to: &lines)

        case let .lookup(answer):
            lines.append("## Lookup \(job.jobID), finished \(timestamp(job.finishedAt))")
            appendLine("Question", job.brief, to: &lines)
            appendLine("Spoken answer", answer.spoken, to: &lines)
            appendLine("Detail", answer.detail, to: &lines)
            if !answer.units.isEmpty {
                lines.append("Report:")
                lines.append(contentsOf: answer.units.map(unitText))
            }
            appendList("Terms", answer.terms.map { "\($0.term): \($0.explanation)" }, to: &lines)
            let facts = answer.facts.trimmingCharacters(in: .whitespacesAndNewlines)
            if !facts.isEmpty, facts != "[]" { lines.append("Facts: \(facts)") }
        }
        return lines.joined(separator: "\n")
    }

    public static func projectText(_ context: RepoContext, history: Bool = true) -> String {
        var sections: [String] = []
        if let readme = context.readme {
            var text = "README (\(readme.path)):\n\(readme.text)"
            if readme.omittedCharacters > 0 {
                text += "\n(README truncated here: \(readme.omittedCharacters) characters omitted)"
            }
            sections.append(text)
        }
        if !context.files.isEmpty {
            sections.append("FOLDERS (tracked files):\n" + RepoContextReader.folderSummary(context.files).joined(separator: "\n"))
        }
        if history, !context.commits.isEmpty {
            let commits = context.commits.map { commit in
                commit.body.isEmpty ? commit.subject : "\(commit.subject)\n\(commit.body)"
            }
            sections.append("RECENT HISTORY (newest first):\n" + commits.joined(separator: "\n---\n"))
        }
        return sections.joined(separator: "\n\n")
    }

    private static func unitText(_ unit: LookupUnit) -> String {
        var parts = ["- [\(unit.kind.rawValue)] \(unit.title)"]
        if !unit.body.isEmpty { parts.append("  \(unit.body)") }
        if let instance = unit.instance, !instance.isEmpty { parts.append("  Instance: \(instance)") }
        parts += unit.items.map { "  * \($0)" }
        if !unit.columns.isEmpty { parts.append("  | " + unit.columns.joined(separator: " | ")) }
        parts += unit.rows.map { "  | " + $0.joined(separator: " | ") }
        parts += unit.nodes.map { node in "  node \(node.label)" + (node.detail.map { ": \($0)" } ?? "") }
        parts += unit.edges.map { "  \($0.from) -> \($0.to): \($0.carries)" }
        parts += unit.messages.map { "  \($0.from) -> \($0.to): \($0.label) \($0.duration)" }
        return parts.joined(separator: "\n")
    }

    private static func appendLine(_ label: String, _ value: String, to lines: inout [String]) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        lines.append("\(label): \(value)")
    }

    private static func appendList(_ label: String, _ values: [String], to lines: inout [String]) {
        guard !values.isEmpty else { return }
        lines.append("\(label):")
        lines.append(contentsOf: values.map { "- \($0)" })
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    // MARK: - Caps

    private static let newestMarker = "[earlier text omitted]\n"
    private static let startMarker = "\n[rest omitted]"

    /// Cut at the first whole line; the marker counts toward the cap.
    static func keepingNewest(_ text: String, cap: Int) -> String {
        guard text.count > cap else { return text }
        var tail = Substring(text.suffix(max(0, cap - newestMarker.count)))
        if let newline = tail.firstIndex(of: "\n"), newline < tail.index(before: tail.endIndex) {
            tail = tail[tail.index(after: newline)...]
        }
        return newestMarker + tail
    }

    /// The marker counts toward the cap.
    static func keepingStart(_ text: String, cap: Int) -> String {
        guard text.count > cap else { return text }
        return String(text.prefix(max(0, cap - startMarker.count))) + startMarker
    }

    private static func trimmingTrailingNewlines(_ text: String) -> String {
        var text = text
        while text.hasSuffix("\n") { text.removeLast() }
        return text
    }
}
