import Base

/// A finished run's result as the conversation keeps it: which task, what Bicycle measured, then the result.
/// The builder keeps the task and measured lines to one line each, so the chat can show the result alone.
struct TaskResultRecord: Equatable {
    static let prefix = "[Task result] "
    static let measuredLabel = "[Measured by Bicycle, trust it over the agent's own words] "
    /// Bounded: it sits in every later request on the conversational path.
    static let resultCap = 2_500
    static let taskCap = 200

    var task: String
    var measured: String?
    var result: String

    /// The chat reply the board wrote wins over the agent's raw report.
    init(run: WorkRun, answer: LookupAnswer) {
        task = run.requestBrief
        measured = run.measured?.summary
        result = answer.chatReply ?? answer.detail
    }

    init(task: String, measured: String?, result: String) {
        self.task = task
        self.measured = measured
        self.result = result
    }

    var text: String {
        let result = self.result.count > Self.resultCap ? String(self.result.prefix(Self.resultCap)) + "…" : self.result
        let task = Self.oneLine(self.task)
        let header = Self.prefix + (task.count > Self.taskCap ? String(task.prefix(Self.taskCap)) + "…" : task)
        var lines = [header]
        if let measured { lines.append(Self.measuredLabel + Self.oneLine(measured)) }
        lines.append(result)
        return lines.joined(separator: "\n")
    }

    static func parse(_ text: String) -> TaskResultRecord? {
        guard text.hasPrefix(prefix) else { return nil }
        var lines = text.components(separatedBy: "\n")[...]
        let task = String(lines.removeFirst().dropFirst(prefix.count))
        var measured: String?
        if let line = lines.first, line.hasPrefix(measuredLabel) {
            measured = String(line.dropFirst(measuredLabel.count))
            lines.removeFirst()
        }
        return TaskResultRecord(task: task, measured: measured, result: lines.joined(separator: "\n"))
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
