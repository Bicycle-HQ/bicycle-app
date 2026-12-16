import Foundation

// The Back phase of an agent run: status chips, asked versus did, flags and next items, computed from
// git and the folder, never from what the agent said. Pure values; the app reads git off the main actor.

/// The work folder as git showed it when the run was bound. Back counts only what is new or moved since.
public struct AgentRunGitStart: Sendable, Equatable, Codable {
    public var head = ""
    /// Empty when HEAD was detached or unknown.
    public var branch = ""
    public var dirty: [String: String] = [:]
    public var worktrees: [String: String] = [:]
    public var branches: [String: String] = [:]

    public init(head: String = "") { self.head = head }

    public static func changed(_ now: [String: String], since before: [String: String]) -> [String] {
        now.filter { before[$0.key] != $0.value }.map(\.key).sorted()
    }

    public static func differing(_ a: [String: String], _ b: [String: String]) -> [String] {
        Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }.sorted()
    }
}

public struct AgentRunGitFacts: Sendable, Equatable, Codable {
    public var isRepo = false
    public var worktree = ""
    public var branch = ""
    public var startHead = ""
    public var head = ""
    /// `nil` when the start is unknown.
    public var commitsSinceStart: Int?
    public var changedFiles: [String] = []
    public var uncommittedFiles: [String] = []
    /// The branch "merged" is checked against. `nil` membership is unknown (no base branch found).
    public var base = ""
    public var baseNote = ""
    public var merged: Bool?
    /// Set when the work was found in another worktree or branch than the one it started in.
    public var elsewhere = ""
    /// `nil` membership is unknown.
    public var upstream = ""
    public var pushed: Bool?
    /// The host's pull request for the pushed `branch`, looked up once per branch.
    public var pullRequest: PullRequestRef?
    /// Newest on-disk mtime of the changed files (the newest commit when none is on disk).
    public var newestChange: Date?
    /// An app bundle, or the executable of the changed code.
    public var product = ""
    public var productBuiltAt: Date?
    /// When an app from this folder was seen running after its build.
    public var launchedAt: Date?
    public var readAt = Date.distantPast

    public init() {}

    public var worktreeName: String { (worktree as NSString).lastPathComponent }
}

public struct AgentRunBack: Sendable, Equatable, Codable {

    /// `yes` is `nil` when Swift could not tell.
    public struct Chip: Sendable, Equatable {
        public var name: String
        public var yes: Bool?
        public var detail: String
    }

    public struct Flag: Sendable, Equatable {
        public enum Kind: String, Sendable, Equatable {
            case reversedRuling = "reversed-ruling"
            case unaskedTests = "unasked-tests"
            case oversized
            case extraWork = "extra-work"
            case stuck
            case broke
            case checkChanged = "check-changed"
        }
        public var kind: Kind
        public var line: String
        /// Commands trimmed.
        public var spoken: String

        public init(kind: Kind, line: String, spoken: String? = nil) {
            self.kind = kind
            self.line = line
            self.spoken = spoken ?? line
        }
    }

    public struct Row: Sendable, Equatable {
        public var tag: String
        public var text: String
        /// `neutral`, `accent`, `warning` or `good`.
        public var tone: String
    }

    public struct NextItem: Sendable, Equatable {
        public var id: String
        public var text: String
        public var approved: Bool
    }

    public struct Adversary: Sendable, Equatable, Codable {
        /// `waiting`: the next adversary starts when the run is back again.
        public enum Status: String, Sendable, Equatable, Codable { case running, waiting, finished, failed, stopped }

        public struct Finding: Sendable, Equatable, Codable {
            public var what: String
            public var command: String
            public var output: String
            /// True when a command the check really ran shows it.
            public var proved: Bool

            public init(what: String, command: String, output: String, proved: Bool) {
                self.what = what
                self.command = command
                self.output = output
                self.proved = proved
            }
        }

        /// One or two adversaries, one after the other.
        public var count: Int
        /// 1-based.
        public var current = 1
        public var status: Status = .running
        public var taskIDs: [UUID] = []
        public var runIDs: [UUID] = []
        public struct Ran: Sendable, Equatable, Codable {
            public var command: String
            public var output: String
            public var failed: Bool

            public init(command: String, output: String, failed: Bool) {
                self.command = command
                self.output = output
                self.failed = failed
            }
        }
        public var ran: [Ran] = []
        /// By call id.
        public var out: [String: String] = [:]
        public var findings: [Finding] = []
        public var failure = ""
        /// HEAD and dirty paths before the current adversary started.
        public var folder = ""
        public var beforeHead = ""
        public var before: [String: String] = [:]
        /// Flagged and left out of the run's changed files.
        public var changedFiles: [String] = []
        public var movedHead = false

        public init(count: Int) { self.count = max(1, min(2, count)) }

        public var proved: [Finding] { findings.filter(\.proved) }
        public var unproved: Int { findings.count - proved.count }
    }

    public var facts: AgentRunGitFacts
    public var seenWorking = false
    /// By id.
    public var approved: Set<String> = []
    /// A later change takes the person's "seen working" back.
    public var seenHead = ""
    public var seenChange: Date?
    public var report = ""
    public var adversary: Adversary?

    public init(facts: AgentRunGitFacts) { self.facts = facts }

    // MARK: Chips

    public var chips: [Chip] {
        let f = facts
        let changed = !f.changedFiles.isEmpty || (f.commitsSinceStart ?? 0) > 0
        let place = f.branch.isEmpty ? f.worktreeName : f.branch
        guard f.isRepo else {
            return ["Done", "Built", "Merged", "Pushed", "Hand-run"].map {
                Chip(name: $0, yes: $0 == "Done" ? seenWorking : nil, detail: "not a git folder")
            }
        }
        var chips: [Chip] = []
        chips.append(Chip(name: "Done", yes: seenWorking,
                          detail: seenWorking ? "you saw it work on \(place)" : "not seen working on \(place)"))
        let built: Chip
        if !changed {
            built = Chip(name: "Built", yes: nil, detail: "nothing changed in \(f.worktreeName)")
        } else if f.product.isEmpty || f.productBuiltAt == nil {
            built = Chip(name: "Built", yes: false, detail: "no build found in \(f.worktreeName)")
        } else if let builtAt = f.productBuiltAt, let changeAt = f.newestChange, builtAt < changeAt {
            built = Chip(name: "Built", yes: false, detail: "\(f.product) in \(f.worktreeName) is older than the change")
        } else {
            built = Chip(name: "Built", yes: true, detail: "\(f.product) in \(f.worktreeName)")
        }
        chips.append(built)
        let commits = f.commitsSinceStart ?? 0
        if commits == 0 && f.commitsSinceStart != nil {
            chips.append(Chip(name: "Merged", yes: false, detail: "nothing committed on \(place)"))
            chips.append(Chip(name: "Pushed", yes: false, detail: "nothing committed on \(place)"))
        } else {
            chips.append(Chip(name: "Merged", yes: f.merged, detail: f.base.isEmpty
                ? (f.startHead.isEmpty ? "start of the work unknown" : "no base branch found for \(place)")
                : f.branch == f.base ? "committed on \(f.base)"
                : "\(place) into \(f.base)" + (f.baseNote.isEmpty ? "" : ", \(f.baseNote)")))
            chips.append(Chip(name: "Pushed", yes: f.pushed, detail: f.upstream.isEmpty
                ? "\(place) has no upstream" : "\(place) to \(f.upstream)"))
        }
        let ranAfterBuild = f.launchedAt != nil
        chips.append(Chip(name: "Hand-run", yes: ranAfterBuild || seenWorking, detail: ranAfterBuild
            ? "\(f.product.isEmpty ? f.worktreeName : f.product) opened after a build newer than the change"
            : seenWorking ? "you ran it on \(place)" : "not run since the build in \(f.worktreeName)"))
        return chips
    }

    // MARK: Asked versus did

    public static func askedVersusDid(_ run: AgentRunSession, back: AgentRunBack,
                                      rows: [AgentRunHelpers.DecisionRow]) -> [Row] {
        let f = back.facts
        var out: [Row] = []
        let asked = run.briefTask.isEmpty ? (run.goal.isEmpty ? run.request : run.goal) : run.briefTask
        out.append(Row(tag: "Asked", text: asked, tone: "accent"))
        let names = f.changedFiles.map { ($0 as NSString).lastPathComponent }
        let fileLine = names.count > 5 ? names.prefix(5).joined(separator: ", ") + " and \(names.count - 5) more"
            : names.joined(separator: ", ")
        var did = names.isEmpty ? "Git shows no changed file" : "Git shows \(names.count) changed file(s): \(fileLine)"
        if let commits = f.commitsSinceStart {
            did += commits == 0 ? ", none committed" : ", \(commits) commit(s)"
        }
        if !f.branch.isEmpty { did += " on \(f.branch)" }
        if !f.uncommittedFiles.isEmpty, (f.commitsSinceStart ?? 0) > 0 {
            did += ". \(f.uncommittedFiles.count) file(s) are not committed"
        }
        out.append(Row(tag: "Did", text: did + ".", tone: names.isEmpty ? "warning" : "neutral"))
        if !f.elsewhere.isEmpty {
            out.append(Row(tag: "Where", text: f.elsewhere, tone: "accent"))
        }
        if !back.report.isEmpty {
            out.append(Row(tag: "It says", text: back.report, tone: "neutral"))
        }
        let planned = run.shownParts.map(\.path)
        for path in planned.prefix(6) {
            let hit = f.changedFiles.contains { sameFile($0, path) }
            out.append(Row(tag: hit ? "Changed" : "Untouched", text: "Planned: " + (path as NSString).lastPathComponent,
                           tone: hit ? "good" : "neutral"))
        }
        // The agent's log is its own claim, and the row says so.
        let proofs = rows.compactMap { row -> String? in
            let result = row.result.trimmingCharacters(in: .whitespaces)
            guard result.lowercased().hasPrefix("proved by") else { return nil }
            return String(result.dropFirst("proved by".count)).trimmingCharacters(in: .whitespaces)
        }
        // Each done-when check gets its own verdict row.
        if !run.doneWhen.isEmpty {
            out.append(Row(tag: "Its log", text: proofs.isEmpty
                ? "No row says what proved the work."
                : "Proved by " + proofs.suffix(3).joined(separator: "; ") + ". This is the agent's own record.",
                tone: proofs.isEmpty ? "warning" : "neutral"))
        }
        let tests = f.changedFiles.filter(AgentRunHelpers.isTestFile)
        let testRuns = run.helpers?.testRuns ?? 0
        out.append(Row(tag: "Tests", text: (tests.isEmpty ? "No test file changed" : "\(tests.count) test file(s) changed")
                       + (testRuns == 0 ? "; no test command ran." : "; a test command ran \(testRuns) time(s)."),
                       tone: "neutral"))
        for item in run.outOfScope.prefix(3) {
            out.append(Row(tag: "Not asked", text: item, tone: "neutral"))
        }
        return out
    }

    static func sameFile(_ changed: String, _ planned: String) -> Bool {
        let trimmed = planned.hasPrefix("./") ? String(planned.dropFirst(2)) : planned
        if changed == trimmed || changed.hasSuffix("/" + trimmed) || trimmed.hasSuffix("/" + changed) { return true }
        return AgentRunHelpers.inPlanFolder(changed, [planned])
    }

    // MARK: Flags

    static let reversalWords = ["instead of", "reversed", "reverse the", "contrary to", "against the brief",
                                "overrode", "override the", "ignored the", "rather than what", "changed the decision"]

    static let estimatePattern = try? NSRegularExpression(
        pattern: #"\b(\d+|a few|several|two|three|four|five|six)\s*(-|to)?\s*(\d+\s*)?(days?|weeks?|months?|sprints?)\b"#,
        options: [.caseInsensitive])

    public static func flags(_ run: AgentRunSession, back: AgentRunBack,
                             rows: [AgentRunHelpers.DecisionRow]) -> [Flag] {
        let f = back.facts
        var out: [Flag] = []
        if !run.decisions.isEmpty {
            for row in rows {
                let text = (row.what + " " + row.why).lowercased()
                guard reversalWords.contains(where: text.contains) else { continue }
                out.append(Flag(kind: .reversedRuling, line: "It may have gone against a decision: \(row.what)",
                                spoken: "It may have gone against a decision: " + trimmed(row.what, 80)))
            }
        }
        let tests = f.changedFiles.filter(AgentRunHelpers.isTestFile)
        if run.helpers?.briefSaysNoTests == true, !tests.isEmpty {
            let names = tests.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            out.append(Flag(kind: .unaskedTests, line: "It wrote tests, and the brief said no tests: \(names)."))
        }
        let planPaths = run.shownParts.map(\.path)
        if !planPaths.isEmpty {
            let extra = f.changedFiles.filter {
                !AgentRunHelpers.isTestFile($0) && !AgentRunHelpers.inPlan($0, planPaths) && !$0.hasPrefix(".bicycle/")
            }
            if !extra.isEmpty {
                let names = extra.prefix(4).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                out.append(Flag(kind: .extraWork, line: "It changed \(extra.count) file(s) outside the plan: \(names)"
                                + (extra.count > 4 ? " and more." : ".")))
            }
        }
        let count = f.changedFiles.count
        let actual = sizeOfChange(files: count)
        if rank(actual) > rank(run.size) {
            out.append(Flag(kind: .oversized, line: "The plan said a \(run.size) task. It changed \(count) files."))
        }
        let said = ([back.report] + rows.map { $0.what + " " + $0.why }).joined(separator: "\n")
        if let regex = estimatePattern,
           let match = regex.firstMatch(in: said, range: NSRange(said.startIndex..., in: said)),
           let range = Range(match.range, in: said) {
            out.append(Flag(kind: .oversized, line: "It gave a long estimate: \"\(said[range])\". Check it before you plan on it."))
        }
        for helper in run.helpers?.helpers ?? [] where helper.state == .stuck && !helper.flag.isEmpty {
            let name = helper.isMain ? "The main agent" : "Helper \(helper.number)"
            out.append(Flag(kind: .stuck, line: "\(name) ended stuck: \(helper.flag)"))
        }
        for finding in back.adversary?.proved ?? [] {
            out.append(Flag(kind: .broke, line: finding.what + " Proved by: " + finding.command,
                            spoken: finding.what + " Proved by: " + trimmed(finding.command, 80)))
        }
        if let check = back.adversary, !check.changedFiles.isEmpty || check.movedHead {
            let names = check.changedFiles.prefix(4).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            var line = check.changedFiles.isEmpty ? "" : "The check changed files: \(names)"
                + (check.changedFiles.count > 4 ? " and \(check.changedFiles.count - 4) more." : ".")
            if check.movedHead { line += (line.isEmpty ? "" : " ") + "The check moved HEAD." }
            out.append(Flag(kind: .checkChanged, line: line + " They are left out of the run's changes."))
        }
        return out
    }

    public static func trimmed(_ text: String, _ limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }

    /// Reversed rulings and proved failures at most `cap` each; the rest counted.
    public static func spokenFlags(_ flags: [Flag], cap: Int = 3) -> [String] {
        var seen: [Flag.Kind: Int] = [:]
        var out: [String] = []
        for flag in flags {
            seen[flag.kind, default: 0] += 1
            if [.reversedRuling, .broke].contains(flag.kind), seen[flag.kind, default: 0] > cap { continue }
            out.append(flag.spoken)
        }
        for kind in [Flag.Kind.reversedRuling, .broke] where seen[kind, default: 0] > cap {
            out.append("And \(seen[kind, default: 0] - cap) more \(kind == .broke ? "proved failure(s)" : "possible reversed decision(s)") on the island.")
        }
        return out
    }

    public static func sizeOfChange(files: Int) -> String {
        files <= 2 ? "small" : files <= 8 ? "medium" : "large"
    }

    static func rank(_ size: String) -> Int { ["small": 0, "medium": 1, "large": 2][size] ?? 0 }

    // MARK: Next

    /// In order: commit, merge, push, the hand check, the adversarial check when offered.
    public static func next(_ run: AgentRunSession, back: AgentRunBack) -> [NextItem] {
        let f = back.facts
        var items: [NextItem] = []
        func add(_ id: String, _ text: String) {
            items.append(NextItem(id: id, text: text, approved: back.approved.contains(id)))
        }
        let place = f.branch.isEmpty ? "this folder" : f.branch
        if f.isRepo, !f.uncommittedFiles.isEmpty {
            let names = f.uncommittedFiles.prefix(6).joined(separator: ", ")
            add("commit", "Commit the \(f.uncommittedFiles.count) file(s) this run changed on \(place): \(names)"
                + (f.uncommittedFiles.count > 6 ? " and \(f.uncommittedFiles.count - 6) more." : "."))
        }
        let committed = (f.commitsSinceStart ?? 0) > 0
        if committed, f.merged == false, !f.base.isEmpty, f.branch != f.base {
            add("merge", "Merge \(place) into \(f.base)" + (f.baseNote.isEmpty ? "." : " (\(f.baseNote))."))
        }
        if committed, f.pushed != true {
            add("push", f.upstream.isEmpty ? "Push \(place) and set its upstream." : "Push \(place) to \(f.upstream).")
        }
        if !back.seenWorking {
            let check = run.doneWhen.first ?? (run.goal.isEmpty ? run.request : run.goal)
            add("seen", "Run it yourself and approve when you see it work: \(check)")
        }
        if offersAdversary(run, back: back), back.adversary == nil {
            add("adversary", adversaryOffer(run, back: back))
        }
        return items
    }

    public static func stageCommand(_ paths: [String]) -> String {
        "git add -- " + paths.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }

    // MARK: Adversarial check

    /// `adversary_when` in the contract. Small changes never get the check.
    public static let defaultAdversaryWhen = ["medium", "large", "risky"]
    /// `risky_paths` in the contract.
    public static let defaultRiskyPaths = ["audio", "floor", "journal", "migration", "schema", "database", "storage"]

    /// The larger of the plan's size and the size git shows.
    public static func effectiveSize(_ run: AgentRunSession, back: AgentRunBack) -> String {
        let actual = sizeOfChange(files: back.facts.changedFiles.count)
        return rank(actual) > rank(run.size) ? actual : run.size
    }

    public static func touchesRiskyArea(_ run: AgentRunSession, back: AgentRunBack) -> Bool {
        if run.risky { return true }
        let words = run.riskyPaths
        return back.facts.changedFiles.contains { path in
            let lowered = path.lowercased()
            return words.contains { lowered.contains($0) }
        }
    }

    public static func offersAdversary(_ run: AgentRunSession, back: AgentRunBack) -> Bool {
        guard !back.facts.changedFiles.isEmpty else { return false }
        let size = effectiveSize(run, back: back)
        guard size != "small" else { return false }
        return run.adversaryWhen.contains(size)
            || (run.adversaryWhen.contains("risky") && touchesRiskyArea(run, back: back))
    }

    /// Two for a large and risky change, else one.
    public static func adversaryCount(_ run: AgentRunSession, back: AgentRunBack) -> Int {
        effectiveSize(run, back: back) == "large" && touchesRiskyArea(run, back: back) ? 2 : 1
    }

    static func adversaryOffer(_ run: AgentRunSession, back: AgentRunBack) -> String {
        let count = adversaryCount(run, back: back)
        let why = touchesRiskyArea(run, back: back) ? "it touches a risky area" : "it is a \(effectiveSize(run, back: back)) change"
        return "Try to break it: \(count == 1 ? "a second agent runs" : "two agents run, one after the other, and")"
            + " the change to find a failure, because \(why). Only a failure a run shows is kept."
    }

    public static let findingMarker = "FINDING"

    /// Break the change with real runs, change nothing, report each failure in a fixed form. The job line and the
    /// section are the agent-run pack's (`adversary-job.md`, `adversary.md`); this fills in the run's facts.
    public static func adversaryJob(_ run: AgentRunSession, back: AgentRunBack, number: Int,
                                    earlier: [Adversary.Finding]) -> (line: String, howTo: String?)? {
        guard let pack = PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.workRequestSubject)?
            .presentation else { return nil }
        func list(_ items: [String]) -> String {
            items.isEmpty ? "- none" : items.map { "- " + $0 }.joined(separator: "\n")
        }
        let f = back.facts
        let angle = number == 1 ? pack.prompt("adversary_first")
            : pack.prompt("adversary_again", filling: ["earlier": list(earlier.map(\.what))])
        return pack.job("adversary", filling: [
            "purpose": run.goal.isEmpty ? run.request : run.goal,
            "branch": f.branch.isEmpty ? "unknown" : f.branch,
            "files": list(Array(f.changedFiles.prefix(30))),
            "done_when": list(run.doneWhen),
            "angle": angle ?? "",
            "marker": findingMarker,
        ])
    }

    public static func findings(in report: String) -> [(what: String, command: String, output: String)] {
        report.split(whereSeparator: \.isNewline).compactMap { line in
            var text = line.trimmingCharacters(in: .whitespaces)
            while let first = text.first, "-*` ".contains(first) { text.removeFirst() }
            guard text.uppercased().hasPrefix(findingMarker) else { return nil }
            let cells = text.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "`")) }
            guard cells.count >= 3, !cells[1].isEmpty else { return nil }
            return (cells[1], cells[2], cells.count > 3 ? cells[3...].joined(separator: " | ") : "")
        }
    }

    /// Proved when the command matches one the check really ran (normalised, leading `cd … &&` dropped)
    /// and that run printed the quoted output (4+ chars), or, with no quote, that run failed.
    public static func proves(_ ran: [Adversary.Ran], command: String, output: String) -> Bool {
        let wanted = commandKey(command)
        guard !wanted.isEmpty else { return false }
        let quote = normalised(output)
        return ran.contains { item in
            guard commandKey(item.command) == wanted else { return false }
            return quote.count >= 4 ? normalised(item.output).contains(quote) : item.failed
        }
    }

    static func normalised(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    static func commandKey(_ text: String) -> String {
        var command = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if command.hasPrefix("cd "), let and = command.range(of: " && ") {
            command = String(command[and.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        return command
    }
}
