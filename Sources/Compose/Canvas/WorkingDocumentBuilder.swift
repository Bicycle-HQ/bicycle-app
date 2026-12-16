import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Turns a background agent's `AgentStreamEvent` stream into the working island's openui-lang document: one chronological `Timeline` of `TimelineStep` rows under a `RunStatus` strip (shape per `web/openui-island/CONTRACT.md`).
/// `tick` drives the elapsed/since-activity counters; `now:` only drives each row's relative timestamp.
public struct WorkingDocumentBuilder: Sendable, Equatable {
    /// The newest this many survive; the earliest fold into one line.
    public static let maxSteps = ActivityFact.maxSteps

    /// Above this many visible rows the older ones fold behind one "… N earlier steps" row, counted together with `maxSteps` folds.
    static let recentWindow = 6

    /// How much of a call's input reaches the card: room for a real `Bash` command or an `Edit`'s strings,
    /// short enough that one call cannot push the rest of the run off the bottom.
    static let maxInputLength = 1000

    static let maxTitleLength = 120

    /// The tail is kept: the most recent words are the most advanced.
    static let maxFoundSoFarLength = 300

    static let maxResultLength = 200

    /// `note(waitingOn:)` writes it; a later `tool_result` must recognise it to clear it.
    static let waitingStatus = "waiting"

    /// `Bash` is absent on purpose: a `cat` inside a shell command cannot be seen, and a guessed count would lie.
    private static let fileReadingTools: Set<String> = ["Read", "Glob"]

    private static let pathKeys = ["file_path", "notebook_path", "path", "pattern"]

    private struct Item: Equatable, Sendable {
        /// Lets a later `tool_result` find its call. Empty for non-call rows.
        var toolUseID = ""
        var isCall = false
        var title: String
        /// Empty for an MCP call, whose phrase already names server and tool.
        var tool: String = ""
        /// "done", "waiting" or "error". "active" and "note" are display-time overlays.
        var status: String = "done"
        var thought: String?
        var commandPreview: String?
        var command: String?
        /// Never the raw payload.
        var resultSummary: String?
        var timestamp: Date
        /// For the step summary model only; never rendered.
        var rawOutput: String?
        /// 0 nothing sent, 1 the call, 2 the call and its output.
        var summarySent = 0
        var endedAt: Date?
    }

    private var title: String
    private var items: [Item] = []
    /// Belong to the next call; until then they render as their own rows.
    private var pendingThoughts: [String] = []
    private var pendingSaid: String?
    private var latestSaid: String?
    private var foldedEarlier = 0
    /// So a result for a folded step is not mistaken for an orphan.
    private var seenToolUseIDs: Set<String> = []
    private var filesRead: Set<String> = []
    private var callCount = 0
    private var elapsed: TimeInterval = 0
    private var sinceLastActivity: TimeInterval = 0
    private var outcomeVariant = "info"
    private var outcomeText = "Working…"
    private var answerOn: Address?
    private var isFinished = false
    private var finishedAt: Date?
    private var modelFoundSoFar: String?
    private var saidSinceBatch: String?
    private var streamsPlanFields = false

    private var headline: String?

    public mutating func retitle(_ title: String) { self.title = title }

    public init(title: String) {
        self.title = title
    }

    public mutating func setHeadline(_ text: String?) {
        headline = text
    }

    public var currentHeadline: String? { headline }

    /// A caller-titled step row; the step summary model never retitles it.
    public mutating func setStepTitle(toolUseID: String, _ text: String) {
        guard !toolUseID.isEmpty,
              let index = items.lastIndex(where: { $0.isCall && $0.toolUseID == toolUseID }) else { return }
        items[index].title = Self.clamp(text, to: Self.maxTitleLength)
        items[index].summarySent = 2
    }

    /// Every step, not only the rendered ones.
    public var stepCount: Int { callCount }

    public var fileCount: Int { filesRead.count }

    public var foundSoFar: String? {
        (modelFoundSoFar ?? latestSaid).map { Self.tail(of: $0, limit: Self.maxFoundSoFarLength) }
    }

    /// Folds one event in and returns the rendered fact it produced, so the ledger stores exactly what the card shows. `nil` for an event that changes nothing visible.
    @discardableResult
    public mutating func ingest(_ event: AgentStreamEvent, now: Date = Date()) -> ActivityFact? {
        switch event.kind {
        case .thinking(let text):
            // The CLI emits thinking blocks with an empty field; a blank "Thinking" row is worse than none.
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            pendingThoughts.append(String(trimmed.prefix(300)))
            // Thoughts are not persisted: too large for the ledger, and nobody opens them after a relaunch.
            return nil

        case .text(let text):
            // The agent's paragraph titles the next step and shows as "Found so far". Plan-field blocks are shown as the field being written, never as JSON.
            // Once the run writes a plan-field block, agent prose after it is not shown.
            if text.contains(PlanFieldBlocks.open) { streamsPlanFields = true }
            guard let trimmed = PlanFieldBlocks.display(text.trimmingCharacters(in: .whitespacesAndNewlines),
                                                        fieldsOnly: streamsPlanFields),
                  !trimmed.isEmpty else { return nil }
            latestSaid = trimmed
            pendingSaid = trimmed
            // The agent's own paragraph wins over the summary model's.
            modelFoundSoFar = nil
            saidSinceBatch = trimmed
            return foundSoFar.map { ActivityFact.assistantText($0) }

        case .toolUse(let id, let name, let inputJSON):
            let input = Self.parseInput(inputJSON)
            let phrase = LookupActivity.phrase(tool: name, input: input)
            let prettyInput = Self.prettyJSON(inputJSON)
            let command = Self.commandText(input: input, phrase: phrase, prettyInput: prettyInput)
            let said = pendingSaid
            pendingSaid = nil
            let thought = pendingThoughts.isEmpty ? nil : pendingThoughts.joined(separator: "\n\n")
            pendingThoughts.removeAll()

            callCount += 1
            if !id.isEmpty { seenToolUseIDs.insert(id) }
            let path = Self.pathRead(tool: name, input: input)
            if let path { filesRead.insert(path) }

            let title = Self.stepTitle(input: input, said: said, tool: name, phrase: phrase)
            let tool = ""
            append(Item(
                toolUseID: id,
                isCall: true,
                title: title,
                tool: tool,
                thought: thought,
                commandPreview: command.preview,
                command: command.full,
                timestamp: now
            ))
            // `path` rides along so a restored card's file count is not zero.
            return .toolUse(id: id, title: title, tool: tool,
                            preview: command.preview, path: path)

        case .toolResult(let toolUseID, let text, let isError):
            if !toolUseID.isEmpty,
               let index = items.lastIndex(where: { $0.isCall && $0.toolUseID == toolUseID }) {
                // A one-line summary, never the payload. The result arriving also clears `waiting`.
                let summary = isError
                    ? String(text.prefix(Self.maxResultLength))
                    : Self.summarizeResult(text)
                items[index].status = isError ? "error" : "done"
                items[index].resultSummary = summary
                items[index].rawOutput = Self.head(text, lines: 15)
                items[index].endedAt = now
                return .toolResult(toolUseID: toolUseID, summary: summary, isError: isError)
            }
            // No row: the step folded away (drop it) or was never seen (a failure is still news).
            guard isError, !seenToolUseIDs.contains(toolUseID) else { return nil }
            let summary = String(text.prefix(Self.maxResultLength))
            append(Item(
                title: "Error",
                status: "error",
                resultSummary: summary,
                timestamp: now
            ))
            return .toolResult(toolUseID: toolUseID, summary: summary, isError: true)

        case .permission(let tool):
            appendPermission(tool: tool, now: now)
            return .permission(tool: tool)

        case .system, .result, .unknown:
            return nil
        }
    }

    /// Replays a stored fact by writing the same `Item` fields `ingest` would, so live and restored cards cannot drift.
    public mutating func ingest(fact: ActivityFact, now: Date = Date()) {
        switch fact {
        case .runStarted, .runEnded:
            break

        case let .assistantText(text):
            latestSaid = text

        case let .toolUse(id, title, tool, preview, path):
            callCount += 1
            if !id.isEmpty { seenToolUseIDs.insert(id) }
            if let path { filesRead.insert(path) }
            append(Item(
                toolUseID: id,
                isCall: true,
                title: title,
                tool: "",
                commandPreview: preview.isEmpty ? nil : preview,
                timestamp: now
            ))

        case let .toolResult(toolUseID, summary, isError):
            if !toolUseID.isEmpty,
               let index = items.lastIndex(where: { $0.isCall && $0.toolUseID == toolUseID }) {
                items[index].status = isError ? "error" : "done"
                items[index].resultSummary = summary
                items[index].endedAt = now
                return
            }
            guard isError, !seenToolUseIDs.contains(toolUseID) else { return }
            append(Item(title: "Error", status: "error", resultSummary: summary, timestamp: now))

        case let .waiting(toolUseID, tool, seconds):
            note(waitingOn: toolUseID, tool: tool, seconds: seconds)

        case let .permission(tool):
            appendPermission(tool: tool, now: now)
        }
    }

    private mutating func appendPermission(tool: String, now: Date) {
        append(Item(
            title: "Permission · \(tool)",
            status: Self.waitingStatus,
            resultSummary: "Waiting for permission: \(tool)",
            timestamp: now
        ))
    }

    /// Pushed in by the clock owner (`WorkingIslandDriver`, every second); this type has no clock of its own.
    public mutating func tick(elapsed: TimeInterval, sinceLastActivity: TimeInterval) {
        self.elapsed = max(0, elapsed)
        self.sinceLastActivity = max(0, sinceLastActivity)
    }

    /// Marks the one call that has been out a long time with nothing back, inline on its row. The run's own timeout still governs.
    @discardableResult
    public mutating func note(waitingOn toolUseID: String, tool: String, seconds: Int) -> ActivityFact? {
        guard let index = items.lastIndex(where: { $0.isCall && $0.toolUseID == toolUseID }),
              items[index].status == "done", items[index].resultSummary == nil else { return nil }
        items[index].status = Self.waitingStatus
        items[index].resultSummary = "\(tool) has not answered for \(seconds) s"
        return .waiting(toolUseID: toolUseID, tool: tool, seconds: seconds)
    }

    /// A failure always wins over a spoken answer. A failed trace marks the erroring step, else the one still waiting, else adds a "Run failed" row.
    /// `answerOn` is where another card shows the answer; the outcome points there instead of repeating it.
    public mutating func finish(spoken: String?, failure: String?, answerOn: Address? = nil, now: Date = Date()) {
        isFinished = true
        finishedAt = now
        if let failure {
            outcomeVariant = "error"
            outcomeText = failure
            if !items.contains(where: { $0.status == "error" }) {
                if let last = items.indices.last, items[last].isCall, items[last].endedAt == nil {
                    items[last].status = "error"
                    items[last].resultSummary = String(failure.prefix(Self.maxResultLength))
                    items[last].endedAt = now
                } else {
                    append(Item(title: "Run failed", status: "error",
                                resultSummary: String(failure.prefix(Self.maxResultLength)),
                                timestamp: now, endedAt: now))
                }
            }
        } else if let answerOn {
            outcomeVariant = "success"
            outcomeText = Self.answerElsewhereText
            self.answerOn = answerOn
        } else {
            outcomeVariant = "success"
            outcomeText = spoken ?? "Done"
        }
    }

    /// `root` first, one statement per line, every referenced id defined once.
    public func render(now: Date = Date()) -> String {
        var rootChildren = ["header"]
        var body: [String] = [
            OpenUILang.statement("header", "CardHeader(\(OpenUILang.string(headline ?? Self.headerTitle(title))), \(OpenUILang.string("")))")
        ]

        body.append(OpenUILang.statement("progress", Self.runStatusCall(
            state: isFinished ? (outcomeVariant == "error" ? "error" : "done") : "active",
            elapsed: Self.clockText(elapsed),
            calls: callCount,
            files: filesRead.count,
            sinceActivity: isFinished ? "" : Self.formatSeconds(sinceLastActivity)
        )))
        rootChildren.append("progress")

        if !isFinished {
            body.append(OpenUILang.statement(
                "synthesis", "Synthesis(\(OpenUILang.string(foundSoFar ?? outcomeText)))"
            ))
            rootChildren.append("synthesis")
        }

        let timeline = timelineStatements(prefix: "", now: now, complete: isFinished)
        body += timeline.statements
        if !timeline.rowIDs.isEmpty {
            body.append(OpenUILang.statement("timeline", "Timeline(\(OpenUILang.list(timeline.rowIDs)))"))
            rootChildren.append("timeline")
        }

        if isFinished {
            body.append(OpenUILang.statement("outcome", "Callout(\(OpenUILang.string(outcomeVariant)), \(OpenUILang.string("Status")), \(OpenUILang.string(outcomeText)))"))
            rootChildren.append("outcome")
            if let answerOn {
                body.append(OpenUILang.statement("answer_b", "Button(\(OpenUILang.string("Show the answer")), "
                    + "Action([@ToAssistant(\(OpenUILang.string(ShowPress.wire(answerOn))))]), \"primary\")"))
                rootChildren.append("answer_b")
            }
        }

        let rootLine = OpenUILang.statement("root", "Card(\(OpenUILang.list(rootChildren)))")
        return ([rootLine] + body).joined(separator: "\n")
    }

    static let answerElsewhereText = "The full answer is on the agent-run card."

    /// Strips the "Working: " prefix the driver adds, so the card has one heading.
    static func headerTitle(_ raw: String) -> String {
        let prefix = "Working: "
        return raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
    }

    /// Shared with `WorkingIslandDriver.foldTitle` so the two cannot drift.
    static func clockText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return "\(total / 60):" + String(format: "%02d", total % 60)
    }

    static func formatSeconds(_ interval: TimeInterval) -> String {
        "\(max(0, Int(interval.rounded())))s"
    }

    // MARK: - Folding the timeline under the answer

    /// The timeline folded into one closed `WorkFold` section, every id prefixed (openui-lang has no scopes), for a question's single answer island.
    /// No header, strip or callout: the answer is the outcome. Always `complete`, so no row shows "active".
    public func renderFolded(prefix: String, title: String, now: Date = Date()) -> (statements: [String], rootID: String) {
        let timeline = timelineStatements(prefix: prefix, now: now, complete: true)
        let innerID = prefix + "timeline"
        let foldID = prefix + "fold"

        var statements = timeline.statements
        var children: [String] = []
        if !timeline.rowIDs.isEmpty {
            statements.append(OpenUILang.statement(innerID, "Timeline(\(OpenUILang.list(timeline.rowIDs)))"))
            children.append(innerID)
        }
        statements.append(OpenUILang.statement(
            foldID, "WorkFold(\(OpenUILang.string(title)), \(OpenUILang.list(children)))"
        ))
        return (statements, foldID)
    }

    /// Shown between the work finishing and the author's first chunk: the agent's last paragraph, else empty.
    public func seedDocument(prefix: String) -> String {
        guard let found = foundSoFar else { return "" }
        let id = prefix + "found"
        return "root = Card(\(OpenUILang.list([id])))\n"
            + OpenUILang.statement(id, "TextContent(\(OpenUILang.string(found)))")
    }

    /// Puts the fold last in the model's `root` list. A root line counts only once it closes (this runs mid-line on every push); until then the fold shows alone under a provisional root.
    public static func combine(document text: String, fold: (statements: [String], rootID: String)) -> String {
        var lines = text.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { isCompleteRootCard($0) }) else {
            return (["root = Card(\(OpenUILang.list([fold.rootID])))"] + fold.statements).joined(separator: "\n")
        }
        lines[index] = insert(fold.rootID, intoRootLine: lines[index])
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return (lines + fold.statements).joined(separator: "\n")
    }

    private static func isCompleteRootCard(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let equals = trimmed.firstIndex(of: "="),
              trimmed[trimmed.startIndex..<equals].trimmingCharacters(in: .whitespaces) == "root" else { return false }
        let call = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        return call.hasPrefix("Card([") && call.contains("]") && call.hasSuffix(")")
    }

    /// An empty list takes no separator.
    private static func insert(_ id: String, intoRootLine line: String) -> String {
        guard let open = line.firstIndex(of: "["),
              let close = line[open...].firstIndex(of: "]") else { return line }
        let inside = line[line.index(after: open)..<close]
        let separator = inside.trimmingCharacters(in: .whitespaces).isEmpty ? "" : ", "
        return String(line[..<close]) + separator + id + String(line[close...])
    }

    // MARK: - Rows

    /// The window slides: the earliest rows fold away once the card is full.
    private mutating func append(_ item: Item) {
        items.append(item)
        while items.count > Self.maxSteps {
            items.removeFirst()
            foldedEarlier += 1
        }
    }

    /// `complete` decides whether the last row may show "active".
    private func timelineStatements(prefix: String, now: Date, complete: Bool) -> (statements: [String], rowIDs: [String]) {
        // A trailing thought shows while live; it moves into the next call's row.
        var rows = items
        for thought in pendingThoughts where rows.count < Self.maxSteps {
            rows.append(Item(title: "Thinking", thought: thought, timestamp: now))
        }

        var body: [String] = []
        var rowIDs: [String] = []
        let heldBack = max(0, rows.count - Self.recentWindow)
        let hiddenCount = foldedEarlier + heldBack

        if hiddenCount > 0 {
            let id = prefix + "earlier"
            let earlierTitle = "… \(hiddenCount) earlier step\(hiddenCount == 1 ? "" : "s")"
            body.append(OpenUILang.statement(id, Self.timelineStepCall(id: id, title: earlierTitle, status: "note")))
            rowIDs.append(id)
        }

        for index in heldBack..<rows.count {
            let row = rows[index]
            let id = "\(prefix)c\(index + 1)"
            let isLive = !complete && index == rows.count - 1
            let status = (isLive && row.status == "done") ? "active" : row.status
            var timestamp = isLive ? "now" : Self.relativeTime(now.timeIntervalSince(row.timestamp))
            // A failed run's trace: each step's elapsed time, to its result, else the next step or the run's end.
            if isFinished, outcomeVariant == "error", row.isCall {
                let end = row.endedAt ?? (index + 1 < rows.count ? rows[index + 1].timestamp : nil) ?? finishedAt
                if let end { timestamp = "took " + Self.durationText(end.timeIntervalSince(row.timestamp)) }
            }
            body.append(OpenUILang.statement(id, Self.timelineStepCall(
                id: id, title: row.title, tool: row.tool, status: status, timestamp: timestamp,
                thought: row.thought ?? "", commandPreview: row.commandPreview ?? "",
                command: row.command ?? "", resultSummary: row.resultSummary ?? ""
            )))
            rowIDs.append(id)
        }

        return (body, rowIDs)
    }

    /// Every field is a string: a bare number or boolean could fail the whole parse. The JS side coerces.
    private static func timelineStepCall(
        id: String, title: String, tool: String = "", status: String, timestamp: String = "",
        thought: String = "", commandPreview: String = "", command: String = "", resultSummary: String = ""
    ) -> String {
        "TimelineStep(" + [id, title, tool, status, timestamp, thought, commandPreview, command, resultSummary]
            .map(OpenUILang.string).joined(separator: ", ") + ")"
    }

    private static func runStatusCall(state: String, elapsed: String, calls: Int, files: Int, sinceActivity: String) -> String {
        "RunStatus(" + [state, elapsed, String(calls), String(files), sinceActivity].map(OpenUILang.string).joined(separator: ", ") + ")"
    }

    // MARK: - Time formatting

    /// Under 5 seconds reads "now", which also keeps tests deterministic.
    static func relativeTime(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        if seconds < 5 { return "now" }
        if seconds < 60 { return "\(seconds)s ago" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        return "\(minutes / 60)h ago"
    }

    /// A step's elapsed time on a failed run's trace: "0.4s", "12s", "2m 05s".
    static func durationText(_ interval: TimeInterval) -> String {
        let interval = max(0, interval)
        if interval < 10 { return String(format: "%.1fs", interval) }
        let seconds = Int(interval.rounded())
        if seconds < 60 { return "\(seconds)s" }
        return String(format: "%dm %02ds", seconds / 60, seconds % 60)
    }

    // MARK: - Deriving what a step says

    /// The call's `description`, then the agent's preceding words, then (for `Bash`) the binary, then `LookupActivity`'s phrase. The tool name is a separate prop, never appended.
    static func stepTitle(input: [String: Any], said: String?, tool name: String, phrase: String) -> String {
        if let description = (input["description"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
            return clamp(description, to: maxTitleLength)
        }
        if let said, !said.isEmpty { return clamp(said, to: maxTitleLength) }
        if name == "Bash" { return bashTitle(input: input) }
        return clamp(phrase, to: maxTitleLength)
    }

    private static func bashTitle(input: [String: Any]) -> String {
        let command: String?
        if let text = input["command"] as? String {
            command = text
        } else if let parts = input["command"] as? [String] {
            command = parts.joined(separator: " ")
        } else {
            command = nil
        }
        guard let command else { return "Running a command" }
        return commandTitle(command)
    }

    /// Unwraps `bash -lc '…'`; the first command of a chain names the step.
    static func commandTitle(_ raw: String) -> String {
        var command = unwrapShell(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        // A leading `cd dir &&` is skipped.
        for separator in ["&&", "||", ";", "|", "\n"] {
            let parts = command.components(separatedBy: separator)
            if parts.count > 1 {
                let first = parts[0].trimmingCharacters(in: .whitespaces)
                command = first.hasPrefix("cd ") ? parts[1...].joined(separator: separator) : first
                command = command.trimmingCharacters(in: .whitespaces)
            }
        }
        let words = shellWords(command)
        guard let first = words.first else { return "Running a command" }
        let binary = (first as NSString).lastPathComponent
        let args = Array(words.dropFirst())
        let operands = args.filter { !$0.hasPrefix("-") }
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        switch binary {
        case "curl", "wget", "http":
            if let target = operands.first(where: { $0.contains("://") || $0.contains("localhost") || $0.contains("127.0.0.1") }) {
                let host = target.replacingOccurrences(of: #"^[a-z]+://"#, with: "", options: .regularExpression)
                return clamp("Checking \(host)", to: maxTitleLength)
            }
            return "Fetching a URL"
        case "npm", "pnpm", "yarn", "bun", "npx":
            let rest = args.prefix(3).joined(separator: " ")
            let starts = args.contains { ["dev", "start", "serve", "preview"].contains($0) }
            return clamp((starts ? "Starting " : "Running ") + "\(binary) \(rest)", to: maxTitleLength)
        case "cp", "rsync", "ditto":
            if operands.count >= 2 { return clamp("Copying \(name(operands[0])) to \(name(operands[operands.count - 1]))", to: maxTitleLength) }
            return "Copying files"
        case "mv":
            if operands.count >= 2 { return clamp("Moving \(name(operands[0])) to \(name(operands[operands.count - 1]))", to: maxTitleLength) }
            return "Moving files"
        case "rg", "grep", "ag", "ack":
            if let pattern = operands.first { return clamp("Searching for '\(pattern)'", to: maxTitleLength) }
            return "Searching"
        case "find", "fd", "ls", "tree":
            return operands.first.map { clamp("Listing \(name($0))", to: maxTitleLength) } ?? "Listing files"
        case "cat", "sed", "head", "tail", "less", "nl", "wc", "bat":
            if let file = operands.last(where: { $0.contains(".") || $0.contains("/") }) {
                return clamp("Reading \(name(file))", to: maxTitleLength)
            }
            return "Reading a file"
        case "git":
            switch operands.first {
            case "status", "diff", "show", "log": return "Checking git changes"
            case "commit": return "Committing changes"
            case let sub?: return "Running git \(sub)"
            case nil: return "Running git"
            }
        case "mkdir": return operands.first.map { "Making \(name($0))" } ?? "Making a folder"
        case "rm": return operands.first.map { "Removing \(name($0))" } ?? "Removing files"
        case "swift", "xcodebuild", "make", "cargo", "go":
            return clamp("Running \(binary) \(operands.first ?? "")".trimmingCharacters(in: .whitespaces), to: maxTitleLength)
        case "python", "python3", "node", "ruby":
            return operands.first.map { clamp("Running \(name($0))", to: maxTitleLength) } ?? "Running \(binary)"
        default:
            return binary.isEmpty ? "Running a command" : "Running \(binary)"
        }
    }

    private static func unwrapShell(_ command: String) -> String {
        let pattern = #"^(?:/[\w/]*/)?(?:ba|z)?sh\s+-l?c\s+"#
        guard let range = command.range(of: pattern, options: .regularExpression) else { return command }
        var inner = String(command[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let quote = inner.first, quote == "'" || quote == "\"", inner.count >= 2, inner.last == quote {
            inner = String(inner.dropFirst().dropLast())
        }
        return inner
    }

    private static func shellWords(_ command: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        for character in command {
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character == " " || character == "\t" {
                if !current.isEmpty { words.append(current); current = "" }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// Capped at 1,500 characters.
    private static func head(_ text: String, lines: Int) -> String {
        String(text.split(separator: "\n", omittingEmptySubsequences: false).prefix(lines)
            .joined(separator: "\n").prefix(1500))
    }

    // MARK: - Step summaries

    public struct SummaryStep: Sendable, Equatable {
        public let id: String
        public let command: String
        public let output: String?
    }

    /// Steps new since the last batch (or whose output arrived since), and the agent's own words.
    public struct SummaryBatch: Sendable, Equatable {
        public let steps: [SummaryStep]
        public let agentText: String?
    }

    /// `nil` when there is nothing new.
    public mutating func takeSummaryBatch() -> SummaryBatch? {
        var steps: [SummaryStep] = []
        for index in items.indices where items[index].isCall && !items[index].toolUseID.isEmpty {
            let target = items[index].rawOutput == nil ? 1 : 2
            guard items[index].summarySent < target else { continue }
            items[index].summarySent = target
            steps.append(SummaryStep(id: items[index].toolUseID,
                                     command: String((items[index].command ?? items[index].title).prefix(600)),
                                     output: items[index].rawOutput))
        }
        let said = saidSinceBatch
        saidSinceBatch = nil
        guard !steps.isEmpty || said != nil else { return nil }
        return SummaryBatch(steps: steps, agentText: said.map { String($0.prefix(1500)) })
    }

    /// The model's "found so far" is used unless the agent wrote its own paragraph in that batch or since.
    public mutating func applySummaries(_ titles: [String: String], foundSoFar found: String?,
                                        agentSpokeInBatch: Bool) {
        for index in items.indices {
            guard let sentence = titles[items[index].toolUseID]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sentence.isEmpty else { continue }
            items[index].title = Self.clamp(sentence, to: Self.maxTitleLength)
        }
        if let found, !found.isEmpty, !agentSpokeInBatch, saidSinceBatch == nil {
            modelFoundSoFar = found
        }
    }

    private static func pathRead(tool name: String, input: [String: Any]) -> String? {
        guard fileReadingTools.contains(name) else { return nil }
        for key in pathKeys {
            if let value = input[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func clamp(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit))
        guard let space = head.lastIndex(of: " "), head.distance(from: head.startIndex, to: space) > limit / 2
        else { return head + "…" }
        return String(head[head.startIndex..<space]) + "…"
    }

    /// The tail: the most recent words are the most advanced.
    private static func tail(of text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return "…" + text.suffix(limit)
    }

    // MARK: - Deriving text from payloads

    /// Malformed JSON degrades to an empty input, matching `phrase`'s tolerance.
    private static func parseInput(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    /// A literal `command` string (`Bash`) is shown bare; other tools show their pretty-printed input, with the phrase as preview.
    static func commandText(input: [String: Any], phrase: String, prettyInput: String) -> (preview: String, full: String) {
        if let command = input["command"] as? String, !command.isEmpty {
            let oneLine = command.replacingOccurrences(of: "\n", with: " ⏎ ").trimmingCharacters(in: .whitespaces)
            return (clipOneLine(oneLine), clip(command))
        }
        return (clipOneLine(phrase), prettyInput)
    }

    /// Search-shaped payloads become "N hits · top: a, b"; anything else a one-line preview.
    static func summarizeResult(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data),
           let summary = summarizeJSONResult(object) {
            return summary
        }
        let oneLine = trimmed.replacingOccurrences(of: "\n", with: " ")
        return oneLine.count > Self.maxResultLength ? String(oneLine.prefix(Self.maxResultLength)) + "…" : oneLine
    }

    private static func summarizeJSONResult(_ object: Any) -> String? {
        let hitsKeys = ["hits", "results", "matches", "items"]
        let array: [Any]?
        if let arr = object as? [Any] {
            array = arr
        } else if let dict = object as? [String: Any] {
            array = hitsKeys.compactMap { dict[$0] as? [Any] }.first
        } else {
            array = nil
        }
        guard let array, !array.isEmpty else { return nil }

        let labelKeys = ["file", "path", "title", "name", "id", "symbol"]
        let labels: [String] = array.prefix(2).compactMap { element in
            guard let dict = element as? [String: Any] else { return nil }
            for key in labelKeys {
                guard let value = dict[key] as? String, !value.isEmpty else { continue }
                if let line = dict["line"] as? Int { return "\(value):\(line)" }
                return value
            }
            return nil
        }

        let noun = array.count == 1 ? "hit" : "hits"
        guard !labels.isEmpty else { return "\(array.count) \(noun)" }
        let suffix = array.count > labels.count ? ", …" : ""
        return "\(array.count) \(noun) · top: \(labels.joined(separator: ", "))\(suffix)"
    }

    /// Keys sorted so renders never differ; clipped on a line boundary. Unparseable input passes through verbatim (decode clips at 4,000 characters).
    static func prettyJSON(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else { return clip(json) }
        if let dictionary = object as? [String: Any], dictionary.isEmpty { return "{}" }
        guard let pretty = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ), let text = String(data: pretty, encoding: .utf8) else { return clip(json) }
        return clip(normalizeKeySeparators(text))
    }

    /// Darwin pretty-prints `"key" : value`. A scanner, so `" : "` inside a string value is untouched.
    private static func normalizeKeySeparators(_ json: String) -> String {
        var out = ""
        out.reserveCapacity(json.count)
        var inString = false
        var escaped = false
        for character in json {
            if inString {
                out.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                continue
            }
            if character == "\"" { inString = true; out.append(character); continue }
            if character == ":", out.last == " " { out.removeLast() }
            out.append(character)
        }
        return out
    }

    private static func clipOneLine(_ text: String, limit: Int = 90) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    /// Cuts at the last line break before the limit and marks the cut.
    private static func clip(_ text: String) -> String {
        guard text.count > maxInputLength else { return text }
        let head = String(text.prefix(maxInputLength))
        let body = head.lastIndex(of: "\n").map { String(head[head.startIndex..<$0]) } ?? head
        return body + "\n…"
    }
}
