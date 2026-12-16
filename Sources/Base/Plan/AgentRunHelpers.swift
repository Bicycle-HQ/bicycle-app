import Foundation

// The live feed of a dispatched agent run, grouped by helper, keyed by Claude's `parent_tool_use_id`.
// Codex marks no subagents: all of a Codex run is the main agent.

public struct AgentRunHelpers: Sendable, Equatable, Codable {

    public enum State: String, Sendable, Equatable, Codable {
        case working, done, stuck
        case needsYou = "needs_you"
    }

    public struct Step: Sendable, Equatable, Codable {
        /// The tool call id.
        public var id: String
        /// Rule-made.
        public var line: String
        public var at: Date
    }

    /// One row of `.bicycle/decisions.md`.
    public struct DecisionRow: Sendable, Equatable, Codable {
        public var time: String
        public var who: String
        public var what: String
        public var why: String
        public var evidence: String
        public var result: String
        /// What it costs when this decision is wrong. Empty in older logs.
        public var costIfWrong: String

        public init(time: String, who: String, what: String, why: String, evidence: String, result: String,
                    costIfWrong: String = "") {
            self.time = time
            self.who = who
            self.what = what
            self.why = why
            self.evidence = evidence
            self.result = result
            self.costIfWrong = costIfWrong
        }
    }

    /// Swift rules over the stream, not a model.
    public enum Watch: String, Sendable, Equatable, Codable {
        /// Same command, same output, failed a third time with no file changed between.
        case repeated
        case quiet
        /// Same check failed again after two fixes: attack the premise.
        case failingFixes = "failing-fixes"
        case unaskedTest = "unasked-test"
        case outsidePlan = "outside-plan"
        case blocked

        public var state: State {
            switch self {
            case .repeated, .quiet, .failingFixes: .stuck
            case .unaskedTest, .outsidePlan, .blocked: .needsYou
            }
        }

        public var unasked: Bool { self == .unaskedTest || self == .outsidePlan }

        /// A permission wait is asked where the permission is asked; outside-plan shows on the card only.
        public var spoken: Bool { self != .blocked && self != .outsidePlan }
    }

    public struct Alert: Sendable, Equatable {
        public var number: Int
        public var task: String
        public var watch: Watch
        public var line: String
    }

    public struct Helper: Sendable, Equatable, Codable {
        /// `main`, or the id of the `Agent`/`Task` call that started it.
        public var id: String
        /// 0 for the main agent; helpers count from 1 in start order.
        public var number: Int
        public var task: String
        public var state: State = .working
        /// Oldest first, at most `keptSteps`.
        public var steps: [Step] = []
        public var stepCount = 0
        public var files: [String] = []
        public var startedAt: Date
        public var endedAt: Date?
        public var lastStepAt: Date
        public var decision = ""
        /// A decision-log result "proved by …", or "".
        public var proof = ""
        public var flag = ""
        public var watch: Watch?
        /// Failed command+output counts since a file in the run last changed.
        var commandRuns: [String: Int] = [:]
        var failedChecks: [String: Int] = [:]
        var fixedSinceFailure: Set<String> = []

        public var isMain: Bool { id == AgentRunHelpers.mainID }

        public var now: String {
            if !flag.isEmpty { return flag }
            return steps.last?.line ?? (state == .working ? "Starting" : "")
        }

        public var fileLine: String {
            let names = files.map { ($0 as NSString).lastPathComponent }
            guard names.count > 4 else { return names.joined(separator: ", ") }
            return names.prefix(4).joined(separator: ", ") + " and \(names.count - 4) more"
        }

        /// "m:ss".
        public func time(now: Date) -> String {
            let seconds = max(0, Int((endedAt ?? now).timeIntervalSince(startedAt)))
            return String(format: "%d:%02d", seconds / 60, seconds % 60)
        }
    }

    public static let mainID = "main"
    /// The working island keeps all steps.
    public static let keptSteps = 12

    public private(set) var helpers: [Helper]
    /// Call id to helper id, for calls still out.
    private var calls: [String: String] = [:]
    private var commands: [String: String] = [:]
    public var briefSaysNoTests = false
    public var planPaths: [String] = []
    public var testRuns = 0
    /// (helper, watcher) pairs that fired, so the voice speaks of each once.
    private var fired: Set<String> = []
    public static let quietLimit: TimeInterval = 5 * 60
    /// For a helper with a call still out (a long build or test).
    public static let quietLimitCallOut: TimeInterval = 20 * 60
    public static let repeatLimit = 3

    public init(task: String = "Main agent", at: Date = Date()) {
        helpers = [Helper(id: Self.mainID, number: 0, task: task, startedAt: at, lastStepAt: at)]
    }

    public var main: Helper { helpers[0] }

    public var started: [Helper] { Array(helpers.dropFirst()) }

    public func helper(number: Int) -> Helper? { helpers.first { $0.number == number } }

    private func index(of id: String?) -> Int {
        guard let id else { return 0 }
        return helpers.firstIndex { $0.id == id } ?? 0
    }

    // MARK: The stream

    /// Returns the watchers that fired for the first time.
    @discardableResult
    public mutating func ingest(_ event: AgentStreamEvent) -> [Alert] {
        let at = event.at
        var alerts: [Alert] = []
        switch event.kind {
        case let .toolUse(id, name, inputJSON):
            let input = (try? JSONSerialization.jsonObject(with: Data(inputJSON.utf8))) as? [String: Any] ?? [:]
            let owner = index(of: event.parent)
            if name == "Task" || name == "Agent", !id.isEmpty, !helpers.contains(where: { $0.id == id }) {
                let description = ((input["description"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let number = (helpers.map(\.number).max() ?? 0) + 1
                helpers.append(Helper(id: id, number: number,
                                      task: description.isEmpty ? "Helper \(number)" : description,
                                      startedAt: at, lastStepAt: at))
            }
            if !id.isEmpty { calls[id] = helpers[owner].id }
            addStep(owner, Step(id: id, line: LookupActivity.phrase(tool: name, input: input), at: at))
            if name == "Bash", let command = (input["command"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty {
                if !id.isEmpty { commands[id] = command }
                if Self.isTestCommand(command) { testRuns += 1 }
            }
            if ["Write", "Edit", "MultiEdit", "NotebookEdit"].contains(name),
               let path = (input["file_path"] as? String) ?? (input["notebook_path"] as? String), !path.isEmpty,
               !path.contains("/.bicycle/"), !path.hasPrefix(".bicycle/") {
                alerts += changed(owner, path: path)
            }
        case let .toolResult(toolUseID, text, isError):
            let owner = index(of: event.parent ?? calls[toolUseID])
            calls[toolUseID] = nil
            helpers[owner].lastStepAt = at
            if let command = commands.removeValue(forKey: toolUseID) {
                alerts += repeated(owner, command: command, output: text, failed: isError)
                alerts += checked(owner, command: command, failed: isError)
            }
            let lowered = text.lowercased()
            if isError, lowered.contains("requested permissions to") || lowered.contains("permission was denied"),
               let alert = raise(owner, .blocked, "It was refused a permission. It may need you to allow it.") {
                alerts.append(alert)
            }
            // The helper ended, unless the call only launched it in the background (then a `task_notification` ends it).
            if let helper = helpers.firstIndex(where: { $0.id == toolUseID }), helpers[helper].endedAt == nil {
                let lowered = text.lowercased()
                if !lowered.contains("launched") && !lowered.contains("running in the background") {
                    end(helper, failed: isError, at: at)
                }
            }
        case .text:
            helpers[index(of: event.parent)].lastStepAt = at
        case let .system(subtype):
            guard subtype == "task_notification", let id = event.parent,
                  let helper = helpers.firstIndex(where: { $0.id == id }), helpers[helper].endedAt == nil else { return alerts }
            end(helper, failed: (event.status ?? "completed") != "completed", at: at)
        case let .permission(tool):
            // A `control_request` names no helper: it is the helper's only when exactly one runs and the main agent waits on it.
            var owner = index(of: event.parent)
            if event.parent == nil {
                let open = helpers.indices.dropFirst().filter { helpers[$0].endedAt == nil }
                if open.count == 1, calls[helpers[open[0]].id] == Self.mainID { owner = open[0] }
            }
            if let alert = raise(owner, .blocked, "It waits for permission to use \(tool).") { alerts.append(alert) }
        default:
            break
        }
        return alerts
    }

    // MARK: Watchers

    /// Resets the run's failed-command counts, marks failed checks as having a fix to test.
    private mutating func changed(_ owner: Int, path: String) -> [Alert] {
        var alerts: [Alert] = []
        if !helpers[owner].files.contains(path) { helpers[owner].files.append(path) }
        for index in helpers.indices {
            helpers[index].commandRuns = [:]
            if helpers[index].watch == .repeated { clearFlag(index) }
        }
        helpers[owner].fixedSinceFailure.formUnion(helpers[owner].failedChecks.keys)
        let name = (path as NSString).lastPathComponent
        if briefSaysNoTests, Self.isTestFile(path),
           let alert = raise(owner, .unaskedTest, "It wrote a test file (\(name)). The brief said no tests.") {
            alerts.append(alert)
        }
        if !planPaths.isEmpty, !Self.isTestFile(path), !Self.inPlan(path, planPaths),
           let alert = raise(owner, .outsidePlan, "It changed \(name), which is outside the plan.") {
            alerts.append(alert)
        }
        return alerts
    }

    /// Read-only commands never count. The third same failure with no file changed is going in circles.
    private mutating func repeated(_ owner: Int, command: String, output: String, failed: Bool) -> [Alert] {
        guard failed, !Self.isReadOnly(command) else { return [] }
        let key = command + "\u{0}" + output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000)
        let runs = (helpers[owner].commandRuns[key] ?? 0) + 1
        helpers[owner].commandRuns[key] = runs
        guard runs >= Self.repeatLimit else { return [] }
        let what = LookupActivity.phrase(tool: "Bash", input: ["command": command])
        return raise(owner, .repeated, "The same command failed \(runs) times the same way with no change between: "
                     + what).map { [$0] } ?? []
    }

    public static func isReadOnly(_ command: String) -> Bool {
        let segments = command.components(separatedBy: CharacterSet(charactersIn: ";|&\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !segments.isEmpty else { return false }
        return segments.allSatisfy { segment in
            let words = segment.split(separator: " ").map(String.init)
            guard let first = words.first.map({ ($0 as NSString).lastPathComponent }) else { return true }
            if first == "git" {
                let sub = words.dropFirst().first { !$0.hasPrefix("-") } ?? ""
                return ["status", "diff", "log", "show", "branch", "rev-parse", "ls-files", "blame", "remote",
                        "describe", "shortlog", "reflog"].contains(sub)
            }
            if first == "sed" { return !words.contains { $0.hasPrefix("-i") } }
            return ["cd", "ls", "cat", "head", "tail", "grep", "egrep", "rg", "ag", "find", "fd", "pwd", "echo",
                    "wc", "which", "file", "stat", "tree", "less", "more", "sort", "uniq", "awk", "cut", "du", "df",
                    "env", "printenv", "date", "true", "basename", "dirname", "realpath", "jq", "diff"].contains(first)
        }
    }

    /// A check that fails again after two fixes is a wrong premise; a pass clears it.
    private mutating func checked(_ owner: Int, command: String, failed: Bool) -> [Alert] {
        guard failed else {
            helpers[owner].failedChecks[command] = nil
            helpers[owner].fixedSinceFailure.remove(command)
            if helpers[owner].watch == .failingFixes { clearFlag(owner) }
            return []
        }
        let before = helpers[owner].failedChecks[command]
        guard before == nil || helpers[owner].fixedSinceFailure.contains(command) else { return [] }
        let fails = (before ?? 0) + 1
        helpers[owner].failedChecks[command] = fails
        helpers[owner].fixedSinceFailure.remove(command)
        guard fails >= 3 else { return [] }
        let what = LookupActivity.phrase(tool: "Bash", input: ["command": command])
        return raise(owner, .failingFixes, "Two fixes failed the same check (\(what)). The idea behind them may be wrong.")
            .map { [$0] } ?? []
    }

    /// A long build or test (a call still out) gets `quietLimitCallOut` instead of `quietLimit`.
    public mutating func tick(now: Date) -> [Alert] {
        var alerts: [Alert] = []
        for index in helpers.indices where helpers[index].endedAt == nil && helpers[index].watch == nil {
            let quiet = now.timeIntervalSince(helpers[index].lastStepAt)
            if index == 0, started.contains(where: { $0.endedAt == nil }) { continue }
            let callOut = calls.values.contains(helpers[index].id)
            guard quiet >= (callOut ? Self.quietLimitCallOut : Self.quietLimit) else { continue }
            if let alert = raise(index, .quiet, "No new step for \(Int(quiet / 60)) minutes.") { alerts.append(alert) }
        }
        return alerts
    }

    /// Returns the alert only the first time the watcher fires on that helper.
    private mutating func raise(_ index: Int, _ watch: Watch, _ line: String) -> Alert? {
        guard helpers[index].endedAt == nil else { return nil }
        helpers[index].state = watch.state
        helpers[index].flag = line
        helpers[index].watch = watch
        guard fired.insert(helpers[index].id + "/" + watch.rawValue).inserted else { return nil }
        return Alert(number: helpers[index].number, task: helpers[index].task, watch: watch, line: line)
    }

    private mutating func clearFlag(_ index: Int) {
        helpers[index].flag = ""
        helpers[index].watch = nil
        if helpers[index].endedAt == nil { helpers[index].state = .working }
    }

    public mutating func approved(number: Int) {
        guard let index = helpers.firstIndex(where: { $0.number == number }),
              helpers[index].state == .needsYou else { return }
        clearFlag(index)
    }

    public static func stateWords(_ state: State) -> String {
        switch state {
        case .working: "working"
        case .done: "done"
        case .stuck: "stuck"
        case .needsYou: "needs the person"
        }
    }

    public static func isTestFile(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        if components.dropLast().contains(where: { ["tests", "test", "__tests__", "spec", "specs"].contains($0.lowercased()) }) {
            return true
        }
        // `FooTests.swift`, `test_foo.py`, `foo_test.go`, `foo.test.ts` are tests; `Latest.swift`, `contest.py` are not.
        let name = components.last ?? ""
        var parts: [String] = []
        var part = ""
        var previous: Character?
        for char in name {
            if char == "." || char == "_" || char == "-" {
                if !part.isEmpty { parts.append(part) }
                part = ""
            } else {
                if char.isUppercase, let previous, previous.isLowercase || previous.isNumber, !part.isEmpty {
                    parts.append(part)
                    part = ""
                }
                part.append(char)
            }
            previous = char
        }
        if !part.isEmpty { parts.append(part) }
        if parts.count > 1 { parts.removeLast() }
        return parts.contains { ["test", "tests", "spec", "specs"].contains($0.lowercased()) }
    }

    public static func isTestCommand(_ command: String) -> Bool {
        let lowered = command.lowercased()
        return ["swift test", "xcodebuild test", "npm test", "npm run test", "pnpm test", "yarn test", "bun test",
                "pytest", "go test", "cargo test", "vitest", "jest", "rspec", "mix test", "gradle test", "mvn test",
                "python -m unittest", "make test"].contains { lowered.contains($0) }
    }

    /// Same top-level module as a part (`Sources/Work/…`, `web/…`). A part at the root matches only itself.
    public static func inPlan(_ path: String, _ parts: [String]) -> Bool {
        parts.contains { part in
            let trimmed = part.hasPrefix("./") ? String(part.dropFirst(2)) : part
            if path == trimmed || path.hasSuffix("/" + trimmed) { return true }
            let key = moduleKey(trimmed)
            guard !key.isEmpty else { return false }
            return path.hasPrefix(key + "/") || path.contains("/" + key + "/")
        }
    }

    static let sourceRoots: Set<String> = ["sources", "source", "src", "lib", "libs", "tests", "test", "app", "apps",
                                           "packages", "pkg", "cmd", "internal", "modules", "crates", "services"]

    /// First folder, or first two when the first only holds modules (`Sources/Work`). Empty at the root.
    static func moduleKey(_ path: String) -> String {
        let components = path.split(separator: "/").map(String.init).filter { $0 != "." }
        let folders = components.dropLast()
        guard let first = folders.first else { return "" }
        if sourceRoots.contains(first.lowercased()), folders.count >= 2 { return first + "/" + folders[1] }
        return first
    }

    public static func inPlanFolder(_ path: String, _ parts: [String]) -> Bool {
        parts.contains { part in
            let trimmed = part.hasPrefix("./") ? String(part.dropFirst(2)) : part
            if path == trimmed || path.hasSuffix("/" + trimmed) { return true }
            let folder = (trimmed as NSString).deletingLastPathComponent
            guard !folder.isEmpty, folder != "/" else { return false }
            let fileFolder = (path as NSString).deletingLastPathComponent
            return fileFolder == folder || fileFolder.hasSuffix("/" + folder)
        }
    }

    /// Whole words ("no tests", not "piano tests"). Read over the out-of-scope list and decisions only.
    public static func saysNoTests(_ text: String) -> Bool {
        guard let regex = noTestsPattern else { return false }
        let lowered = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return regex.firstMatch(in: lowered, range: NSRange(lowered.startIndex..., in: lowered)) != nil
    }

    static let noTestsPattern = try? NSRegularExpression(
        pattern: #"\b(?:no|without|skip|not write any|do not write|don't write|do not add|don't add|not add any)\s+"#
            + #"(?:(?:new|unit|automated|any)\s+)*(?:tests?|testing)\b"#)

    private mutating func addStep(_ index: Int, _ step: Step) {
        helpers[index].steps.append(step)
        if helpers[index].steps.count > Self.keptSteps {
            helpers[index].steps.removeFirst(helpers[index].steps.count - Self.keptSteps)
        }
        helpers[index].stepCount += 1
        helpers[index].lastStepAt = step.at
        if helpers[index].watch == .quiet || helpers[index].watch == .blocked { clearFlag(index) }
        if helpers[index].endedAt == nil, helpers[index].watch == nil { helpers[index].state = .working }
    }

    private mutating func end(_ index: Int, failed: Bool, at: Date) {
        helpers[index].endedAt = at
        helpers[index].state = failed ? .stuck : .done
        if failed, helpers[index].flag.isEmpty { helpers[index].flag = "It stopped with an error." }
    }

    /// A stop leaves open helpers done but not proved, with the reason.
    public mutating func finish(failure: String?, stopped: Bool, at: Date) {
        for index in helpers.indices where helpers[index].endedAt == nil {
            helpers[index].endedAt = at
            if index == 0, let failure {
                helpers[index].state = .stuck
                helpers[index].flag = failure
            } else if stopped {
                helpers[index].state = .done
                helpers[index].flag = "Stopped before it finished."
            } else if helpers[index].state != .stuck {
                helpers[index].state = .done
            }
        }
    }

    /// A later run of the same task started: the main agent works again.
    public mutating func reopen(at: Date) {
        helpers[0].endedAt = nil
        helpers[0].state = .working
        helpers[0].flag = ""
        helpers[0].lastStepAt = at
    }

    // MARK: The decision log

    /// Header and separator rows are skipped.
    public static func decisionRows(markdown: String) -> [DecisionRow] {
        markdown.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("|") else { return nil }
            var cells = trimmed.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if cells.first == "" { cells.removeFirst() }
            if cells.last == "" { cells.removeLast() }
            guard cells.count >= 3, cells[0].lowercased() != "time",
                  !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) else { return nil }
            func cell(_ index: Int) -> String { index < cells.count ? cells[index] : "" }
            return DecisionRow(time: cell(0), who: cell(1), what: cell(2), why: cell(3), evidence: cell(4),
                               result: cell(5), costIfWrong: cell(6))
        }
    }

    static func words(_ text: String) -> String {
        let lowered = text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }
        return String(lowered).split(separator: " ").filter { $0 != "helper" }.joined(separator: " ")
    }

    /// `main` is the main agent; another name matches the helper whose task has its words.
    public func helperIndex(who: String) -> Int? {
        let name = Self.words(who)
        if name.isEmpty || name == "main" { return 0 }
        if let number = Int(name), helpers.indices.contains(number), helpers[number].number == number { return number }
        let padded = " " + name + " "
        return helpers.indices.dropFirst().first { index in
            let task = Self.words(helpers[index].task)
            guard !task.isEmpty else { return false }
            return (" " + task + " ").contains(padded) || padded.contains(" " + task + " ")
        }
    }

    /// Rows of a helper not seen yet stay unread.
    public mutating func applyDecisions(_ rows: [DecisionRow]) {
        for row in rows {
            guard let index = helperIndex(who: row.who), !row.what.isEmpty else { continue }
            helpers[index].decision = row.what + (row.why.isEmpty ? "" : " " + row.why)
            let result = row.result.trimmingCharacters(in: .whitespaces)
            if result.lowercased().hasPrefix("proved by") {
                helpers[index].proof = String(result.dropFirst("proved by".count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
    }
}
