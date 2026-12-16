import Foundation
import Synchronization

// One piece of agent work prepared with the person before any agent starts: the goal said back, the plan's
// open questions asked one at a time with a recommendation, nothing sent before "go". Kept per board.

public struct AgentRunSession: Sendable, Equatable, Codable {
    /// The card is presented for the voice walk once; the person's Esc stands.
    public var presentedForWalk = false

    /// Where the loop is. After the send, working or done is read from the run record (`isDone`), never kept here.
    public enum Phase: String, Sendable, Equatable, CaseIterable, Codable {
        case understand, sharpen, shape, dispatch, sent
    }

    /// Shared with the brainstorm.
    public typealias Question = LoopQuestion
    public typealias Decision = LoopDecision
    public typealias AnswerChannel = QuestionLoop.Channel

    /// A likely way the work fails, and the check that catches it.
    public struct FailureMode: Sendable, Equatable, Codable {
        public var failure: String
        public var check: String

        public init(failure: String, check: String = "") {
            self.failure = failure
            self.check = check
        }
    }

    /// One silent read-only run reads the brief as a builder would and sorts each question: `answered`,
    /// `minor` (Bicycle states a call), `theirs` (only the person can answer). A send never waits for it.
    public struct BuilderCheck: Sendable, Equatable, Codable {
        public enum Status: String, Sendable, Equatable, Codable { case none, running, landed, failed, timedOut = "timed-out" }
        public var runID: UUID?
        /// What the check made of its run's end; nil while it waits on the run.
        public var ended: Status?
        /// Running is read from the run coordinator; a run that ended unheard reads as failed.
        public var status: Status {
            ended ?? runID.map { LiveRuns.isLive($0) ? .running : .failed } ?? .none
        }
        /// Started, and its end not yet handled.
        public var isOpen: Bool { runID != nil && ended == nil }
        public var taskID: UUID?
        public var startedAt: Date?
        public var theirs = 0
        public var minor = 0
        public var answered = 0
        public var reason = ""

        public init() {}

        /// No usable answer, or ran past its limit.
        public var didNotFinish: Bool { status == .failed || status == .timedOut }
    }

    public struct BuilderQuestion: Sendable, Equatable, Codable {
        public enum Kind: String, Sendable, Equatable, Codable { case answered, minor, theirs }
        public var ask: String
        public var kind: Kind
        /// `minor`: Bicycle's call. `theirs`: the recommended answer. `answered`: where the brief answers it.
        public var answer: String
        public var why: String

        public init(ask: String, kind: Kind, answer: String = "", why: String = "") {
            self.ask = ask
            self.kind = kind
            self.answer = answer
            self.why = why
        }
    }

    /// The report's verdict on one done-when check, read at Back.
    public struct Verdict: Sendable, Equatable, Codable {
        public enum Kind: String, Sendable, Equatable, Codable {
            case verified, notVerified = "not verified", inconclusive
        }
        public var check: String
        public var kind: Kind
        public var evidence: String

        public init(check: String, kind: Kind, evidence: String = "") {
            self.check = check
            self.kind = kind
            self.evidence = evidence
        }
    }

    public struct Part: Sendable, Equatable, Codable {
        public var path: String
        public var symbol: String
        public var why: String

        public init(path: String, symbol: String = "", why: String = "") {
            self.path = path
            self.symbol = symbol
            self.why = why
        }
    }

    /// The card draws the parts as a data flow (`shape.links`); only the plan call can know it. `from`/`to` are part paths.
    public struct Link: Sendable, Equatable, Codable {
        public var from: String
        public var to: String
        public var carries: String

        public init(from: String, to: String, carries: String) {
            self.from = from
            self.to = to
            self.carries = carries
        }
    }

    /// A step of large work, ending in something the person can check.
    public struct Step: Sendable, Equatable, Codable {
        public var action: String
        public var check: String

        public init(action: String, check: String) {
            self.action = action
            self.check = check
        }
    }

    public var id = UUID()
    /// When the card opened; a brief sent from it carries the board talk since then. Nil for runs saved before.
    public var openedAt: Date? = Date()
    public var board: UUID
    public var request: String
    public var phase: Phase = .understand
    /// `planFailed` when it gave no plan.
    public var planReady = false
    public var planFailed = false
    public var goalSaidBack = ""
    public var goal = ""
    public var size = "small"
    public var risky = false
    public var risk = ""
    public var questions: [Question] = []
    public var stated: [Decision] = []
    public var stressTest = false
    /// The question asked last, which a bare "yes" answers.
    public var askedID: String?
    public var before = ""
    public var after = ""
    public var parts: [Part] = []
    public var links: [Link] = []
    public var outOfScope: [String] = []
    public var steps: [Step] = []
    public var briefTask = ""
    public var briefContext = ""
    public var doneWhen: [String] = []
    public var islandID: String?
    /// The brief doc beside the card (`AgentRunDoc`). Only a run that asks questions has one.
    public var docID: String?
    /// What Bicycle last wrote in each doc section, by heading, so a person's edit is kept.
    public var docWritten: [String: String] = [:]
    /// Sections the person edited, by heading.
    public var personSections: [String: String] = [:]
    /// The brief as the doc shows it, the person's edits included; the send sends this text.
    public var briefMarkdown = ""
    /// The doc was written as the sent brief; Bicycle writes it no more.
    public var docSent = false
    /// `question_limits`; 0 is none.
    public var limits: [String: Int] = ["small": 3, "medium": 4, "large": 0]
    /// `interrogate_when`: a size, or `risky`.
    public var interrogateWhen: [String] = ["large", "risky"]
    /// `x-bicycle.phases`: the sections each phase shows, and its name.
    public var phaseSections: [String: [String]] = [:]
    public var phaseLabels: [String: String] = [:]
    /// Code-graph hits for the request; they come first on the island.
    public var graphParts: [Part] = []
    public var graphSearched = false
    public var explainBack = ""
    /// By its plain name.
    public var agent = ""
    /// Parked after `otherTurnLimit` off-topic turns in a row or `idleLimit` with no step. Keeps its island, takes no turns.
    public var paused = false
    /// When the person fills the card themselves, the voice stops asking and the run waits for "Go with these".
    public var selfFill = false
    /// Text typed in an answer box without "Use my answer", by question id; a Go takes it as the answer.
    public var drafts: [String: String] = [:]
    /// The person said to stop or wait (`LoopPack`).
    public var waiting = false
    /// Send was asked before the loop could send (no plan yet, or no project folder); it goes once it can.
    public var sendPending = false
    /// Hard cap and the count before `enough_to_start`, read from settings at open.
    public var questionCap = Decide.Thresholds.shipped.loopQuestionCap
    public var enoughAfter = Decide.Thresholds.shipped.loopEnoughAfter
    /// The builder check landed after the send, before the work was bound; notes go to the work once it is.
    public var pendingBuilderNotes: String?
    /// Turns in a row Jev read as `other`.
    public var otherTurns = 0
    public var lastActivity = Date()
    /// An offer held after this answers a yes before the run does.
    public var askedAt = Date()
    /// New work asked for while this run is prepared; the voice asked once whether to drop this run for it.
    public var pendingRequest: String?
    /// The turn that opened the run; its attachments go in the brief.
    public var openedOn: UUID?
    /// Set at send to the turn's id, which the run it starts takes as its task id; `workRunID` is set at bind.
    public var workTaskID: UUID?
    public var workRunID: UUID?
    public var workFolder: String?
    public var helpers: AgentRunHelpers?
    /// Rows already in the file before the run; they belong to earlier work.
    public var decisionRowsBefore = 0
    /// The person pressed Tell it on this helper (0 is the main agent); their next words go to the running work.
    public var tellHelper: Int?
    public var tellAt: Date?
    /// The press covers the first person turn after it only (its passes within `tellTurnGrace`).
    public var tellHeardAt: Date?
    public static let tellWindow: TimeInterval = 120
    public static let tellTurnGrace: TimeInterval = 20
    /// The view moved to what the run found; once per run.
    public var foundShown = false
    public var startHead = ""
    /// Git state at bind, so Back counts only what the run did.
    public var gitStart: AgentRunGitStart?
    public var runRows: [AgentRunHelpers.DecisionRow] = []
    public var back: AgentRunBack?
    /// One or two sentences.
    public var lastReport = ""
    /// `adversary_when` and `risky_paths` of the contract.
    public var adversaryWhen: [String] = AgentRunBack.defaultAdversaryWhen
    public var riskyPaths: [String] = AgentRunBack.defaultRiskyPaths

    /// The single fallback question when the plan call gave no plan.
    public static let fallbackQuestionID = "what-matters"

    /// The brainstorm design doc this run starts from. Its settled questions are not asked again.
    public var design: BrainstormHandoff?

    /// What the plan takes as true without proof; shown at Shape so the person can correct it.
    public var assumptions: [String] = []
    /// `steps` are slices from 0, and slice 0 is a tracer bullet.
    public var sliced = false
    public var failureModes: [FailureMode] = []
    /// Beside `standardStops`.
    public var stopWhen: [String] = []
    public var builderCheck = BuilderCheck()
    public var reportDetail = ""

    /// Go goes on without the builder check after this.
    public static let builderCheckLimit: TimeInterval = 90
    public static let failureModeLimit = 5
    public static let linkLimit = 8
    public static let standardStops = [
        "The next step cannot be undone, for example it deletes data, rewrites history or migrates saved data.",
        "The next step is security-sensitive: credentials, permissions, auth, or private data.",
        "The next step has a side effect outside this folder: a push, a message, a payment, or a call to an outside service.",
        "The plan is broken: an assumption is false, a slice cannot be checked, or the work needs a decision the brief does not make.",
    ]

    public static let otherTurnLimit = 2
    public static let idleLimit: TimeInterval = 30 * 60

    public init(board: UUID, request: String) {
        self.board = board
        self.request = request
    }

    /// Before the send, the board's turns are the loop's turns.
    public var isPreparing: Bool { [.understand, .sharpen, .shape, .dispatch].contains(phase) }

    public var isLive: Bool { isPreparing && !paused }

    /// `work` is the run record for `workRunID`. A bound run missing from the record is over.
    public func isDone(_ work: WorkRun?) -> Bool {
        phase == .sent && workRunID != nil && (work?.state.isTerminal ?? true)
    }

    public static func resumes(_ words: String) -> Bool {
        let text = words.lowercased()
        let verbs = ["back to the", "continue the", "resume the", "pick up the", "carry on with the",
                     "return to the"]
        let things = ["run", "agent run", "plan", "work we were", "questions"]
        return verbs.contains { verb in things.contains { text.contains(verb + " " + $0) } }
    }

    /// Large or risky work: every question that changes the build is asked.
    public var interrogates: Bool {
        interrogateWhen.contains(size) || (risky && interrogateWhen.contains("risky"))
    }

    /// `nil` is no limit.
    public var questionLimit: Int? {
        if stressTest || interrogates { return nil }
        guard let limit = limits[size], limit > 0 else { return nil }
        return limit
    }

    /// Questions that change the build (all under a stress test), not parked, cut to the limit.
    public var askable: [Question] {
        let candidates = questions.filter { ($0.changesBuild || stressTest) && !$0.parked }
        guard let limit = questionLimit else { return candidates }
        // The project folder, empty-folder and builder-check questions go on top of the limit.
        let plan = candidates.filter { !QuestionLoop.asksOnTopOfLimit($0) }.prefix(limit).map(\.id)
        let kept = Set(plan)
        return candidates.filter { QuestionLoop.asksOnTopOfLimit($0) || kept.contains($0.id) }
    }

    /// The card shows its form with Go; typing turns on self-fill.
    public var isAsking: Bool { phase == .sharpen || phase == .understand }

    // MARK: Changes

    /// Next is the first open question; none open with the plan ready moves to Shape. Self-fill waits for
    /// "Go with these"; a waiting run moves nowhere.
    public mutating func advance() {
        guard planReady else { return }
        askedID = nextQuestion?.id
        askedAt = Date()
        if askedID == nil, phase == .sharpen || phase == .understand, !selfFill, !waiting { phase = .shape }
        if askedID != nil, phase == .understand { phase = .sharpen }
    }

    /// A clear phrase only ("I'll fill it myself"); anything else stays with Jev's reading of the reply.
    public static func fillsItself(_ words: String) -> Bool {
        let text = words.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let phrases = ["fill it myself", "fill it in myself", "fill them myself", "fill them in myself",
                       "fill it out myself", "fill this myself", "fill this in myself", "fill in the rest myself",
                       "i'll fill it", "i will fill it", "let me fill it", "i'll fill them", "i will fill them",
                       "let me fill them", "i'll do it on the card", "i'll do the rest on the card",
                       "i'll answer on the card", "i'll answer them on the card", "i'll fill in the form",
                       "let me fill in the form", "i'll use the form"]
        return phrases.contains { text.contains($0) }
    }

    /// Fields the plan leaves out keep their value.
    public mutating func apply(plan: [String: Any]) {
        func text(_ value: Any?) -> String {
            ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func texts(_ value: Any?) -> [String] {
            ((value as? [Any]) ?? []).map(text).filter { !$0.isEmpty }
        }
        if !text(plan["goal_said_back"]).isEmpty { goalSaidBack = text(plan["goal_said_back"]) }
        if !text(plan["goal"]).isEmpty { goal = text(plan["goal"]) }
        if ["small", "medium", "large"].contains(text(plan["size"])) { size = text(plan["size"]) }
        if let value = plan["risky"] as? Bool { risky = value }
        risk = text(plan["risk"])
        var seen = Set<String>()
        questions = ((plan["questions"] as? [[String: Any]]) ?? []).enumerated().compactMap { index, item in
            let ask = text(item["ask"])
            let recommended = text(item["recommended"])
            guard !ask.isEmpty, !recommended.isEmpty else { return nil }
            var id = text(item["id"])
            if id.isEmpty || seen.contains(id) { id = "q\(index + 1)" }
            seen.insert(id)
            var question = Question(id: id, ask: ask, recommended: recommended, why: text(item["why"]),
                                    options: LoopOption.parse(item["options"]),
                                    changesBuild: (item["changes_build"] as? Bool) ?? true)
            question.costIfWrong = text(item["cost_if_wrong"])
            question.setShow(item["show"])
            if item["before_start"] as? Bool == true { question.asksBeforeStart = true }
            return question
        }
        // A question the design doc settles is not asked again, even when the plan asks it.
        if let design {
            let settled = Set(design.settledAsks)
            questions.removeAll { settled.contains(BrainstormSession.fold($0.ask)) }
        }
        stated = ((plan["decisions"] as? [[String: Any]]) ?? []).compactMap { item in
            let what = text(item["what"])
            guard !what.isEmpty else { return nil }
            let source = text(item["source"])
            return Decision(questionID: "", what: what, why: text(item["why"]), by: "stated",
                            source: source == "design" || (source.isEmpty && design != nil) ? "design" : "",
                            costIfWrong: text(item["cost_if_wrong"]))
        }
        // Optional sections, so an older plan still fills the session.
        assumptions = texts(plan["assumptions"])
        if let shape = plan["shape"] as? [String: Any] {
            before = text(shape["before"])
            after = text(shape["after"])
            parts = ((shape["parts"] as? [[String: Any]]) ?? []).compactMap { item in
                let path = text(item["path"])
                return path.isEmpty ? nil : Part(path: path, symbol: text(item["symbol"]), why: text(item["why"]))
            }
            links = Array(((shape["links"] as? [[String: Any]]) ?? []).compactMap { item in
                let link = Link(from: text(item["from"]), to: text(item["to"]), carries: text(item["carries"]))
                return link.from.isEmpty || link.to.isEmpty || link.carries.isEmpty || link.from == link.to ? nil : link
            }.prefix(Self.linkLimit))
            outOfScope = texts(shape["out_of_scope"])
            func readSteps(_ value: Any?) -> [Step] {
                ((value as? [[String: Any]]) ?? []).compactMap { item in
                    let action = text(item["do"])
                    return action.isEmpty ? nil : Step(action: action, check: text(item["check"]))
                }
            }
            let slices = readSteps(shape["slices"])
            sliced = !slices.isEmpty
            steps = sliced ? slices : readSteps(shape["steps"])
        }
        if let brief = plan["brief"] as? [String: Any] {
            briefTask = text(brief["task"])
            briefContext = text(brief["context"])
            doneWhen = texts(brief["done_when"])
            failureModes = Array(((brief["failure_modes"] as? [[String: Any]]) ?? []).compactMap { item in
                let failure = text(item["failure"])
                return failure.isEmpty ? nil : FailureMode(failure: failure, check: text(item["check"]))
            }.prefix(Self.failureModeLimit))
            stopWhen = texts(brief["stop_when"])
        }
    }

    public mutating func applyContract(_ contractJSON: String) {
        guard let contract = (try? JSONSerialization.jsonObject(with: Data(contractJSON.utf8))) as? [String: Any],
              let block = contract[PresentationSkill.Presentation.key] as? [String: Any] else { return }
        if let limits = block["question_limits"] as? [String: Any] {
            self.limits = limits.compactMapValues { ($0 as? NSNumber)?.intValue }
        }
        if let when = block["interrogate_when"] as? [String] { interrogateWhen = when }
        if let phases = block["phases"] as? [String: [String]] { phaseSections = phases }
        if let labels = block["phase_labels"] as? [String: String] { phaseLabels = labels }
        if let when = block["adversary_when"] as? [String] { adversaryWhen = when }
        if let paths = block["risky_paths"] as? [String] { riskyPaths = paths.map { $0.lowercased() } }
    }

    // MARK: The shape and the brief

    /// The code-graph hits first, then the plan's parts that name another file.
    public var shownParts: [Part] {
        let found = Set(graphParts.map(\.path))
        return graphParts + parts.filter { !found.contains($0.path) }
    }

    /// Before and after, in one line.
    public var changeLine: String {
        let before = knownBefore
        switch (before.isEmpty, after.isEmpty) {
        case (false, false): return "Now: \(before) After: \(after)"
        case (true, false): return "After: \(after)"
        case (false, true): return "Now: \(before)"
        case (true, true): return ""
        }
    }

    /// A plan that could not read the code writes "not verified" in `before`; that is not real.
    public var knownBefore: String {
        let folded = Self.fold(before)
        let unknown = ["unknown", "not known", "unverified", "not verified", "not checked", "unchecked",
                       "could not verify", "cannot verify", "could not check", "cannot check", "could not read"]
        return folded.isEmpty || unknown.contains(where: folded.contains) ? "" : before
    }

    public static func fold(_ text: String) -> String { QuestionLoop.fold(text) }

    // MARK: Agent-run brief: the builder check

    /// `theirs` join the open questions, `minor` become stated decisions, `answered` are counted. Already open
    /// or decided ones are skipped. Returns the counts added.
    @discardableResult
    public mutating func applyBuilderCheck(_ found: [BuilderQuestion]) -> (theirs: Int, minor: Int, answered: Int) {
        var known = Set(questions.map { Self.fold($0.ask) } + stated.map { Self.fold($0.what) })
        var counts = (theirs: 0, minor: 0, answered: 0)
        for item in found.prefix(5) {
            let key = Self.fold(item.ask)
            guard !key.isEmpty, known.insert(key).inserted else { continue }
            switch item.kind {
            case .answered:
                counts.answered += 1
            case .minor:
                let call = item.answer.isEmpty ? "" : " " + item.answer
                stated.append(Decision(what: item.ask + call, why: item.why, by: "stated", source: "builder-check"))
                counts.minor += 1
            case .theirs:
                var id = "b\(counts.theirs + 1)"
                while questions.contains(where: { $0.id == id }) { id += "x" }
                var question = Question(id: id, ask: item.ask,
                                        recommended: item.answer.isEmpty ? "Decide it now and say why." : item.answer,
                                        why: item.why)
                question.fromBuilderCheck = true
                questions.append(question)
                counts.theirs += 1
            }
        }
        builderCheck.theirs = counts.theirs
        builderCheck.minor = counts.minor
        builderCheck.answered = counts.answered
        return counts
    }

    /// `{"questions": [{"ask", "kind", "answer", "why"}]}`, at most five. Unknown kinds are dropped.
    public static func builderQuestions(in reply: String) -> [BuilderQuestion]? {
        guard let open = reply.firstIndex(of: "{"), let close = reply.lastIndex(of: "}"), open < close,
              let object = (try? JSONSerialization.jsonObject(with: Data(String(reply[open...close]).utf8))) as? [String: Any]
        else { return nil }
        let items = (object["questions"] as? [[String: Any]]) ?? []
        return Array(items.compactMap { item -> BuilderQuestion? in
            let ask = ((item["ask"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ask.isEmpty, let kind = BuilderQuestion.Kind(rawValue: ((item["kind"] as? String) ?? "").lowercased())
            else { return nil }
            return BuilderQuestion(ask: ask, kind: kind,
                                   answer: ((item["answer"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                   why: ((item["why"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }.prefix(5))
    }

    /// A builder check landing after the send never reopens the loop; its findings go to the agent as notes.
    public static func builderNotes(_ found: [BuilderQuestion]) -> String? {
        let lines = found.filter { $0.kind != .answered }.map { item in
            "- " + item.ask + (item.answer.isEmpty ? "" : " Bicycle's call: " + item.answer)
                + (item.why.isEmpty ? "" : " (" + item.why + ")")
        }
        guard !lines.isEmpty else { return nil }
        return "Notes from a builder check that read your brief after it was sent: places a builder might have to"
            + " guess. Take each call unless the code shows it is wrong, and say in your report which ones you"
            + " changed:\n" + lines.joined(separator: "\n")
    }

    // MARK: Agent-run brief: verdicts at Back

    /// An unnamed check is "not verified"; "verified" with no evidence is "inconclusive". With no done-when
    /// check, the goal is check 1.
    public func verdicts(report: String? = nil) -> [Verdict] {
        let text = report ?? (reportDetail.isEmpty ? lastReport : reportDetail + "\n" + lastReport)
        let checks = doneWhen.isEmpty ? [goal.isEmpty ? request : goal] : doneWhen
        let found = Self.verdictLines(text)
        return checks.enumerated().map { index, check in
            let key = Self.fold(check)
            let line = found.first { $0.number == index + 1 }
                ?? found.first { $0.number == nil && !key.isEmpty && Self.fold($0.text).contains(String(key.prefix(40))) }
            guard let line else {
                return Verdict(check: check, kind: .notVerified, evidence: "The report does not name this check.")
            }
            if line.kind == .verified, line.evidence.isEmpty {
                return Verdict(check: check, kind: .inconclusive, evidence: "The report says verified but names no evidence.")
            }
            return Verdict(check: check, kind: line.kind, evidence: line.evidence)
        }
    }

    /// `Check <n>: <verdict> - <evidence>`, or any line with a verdict word after a colon.
    static func verdictLines(_ text: String) -> [(number: Int?, kind: Verdict.Kind, evidence: String, text: String)] {
        guard let pattern = try? NSRegularExpression(
            pattern: #"^[\s\-\*•>#|]*(?:\*\*)?(?:check\s*(\d+)|(.+?))(?:\*\*)?\s*[:.)]\s*(?:\*\*)?\s*(not\s+verified|verified|inconclusive)(?:\*\*)?\b\s*[-—–:,.]*\s*(.*)$"#,
            options: [.caseInsensitive]) else { return [] }
        return text.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            let range = NSRange(line.startIndex..., in: line)
            guard let match = pattern.firstMatch(in: line, range: range) else { return nil }
            func group(_ index: Int) -> String {
                Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
            }
            let word = group(3).lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard let kind = Verdict.Kind(rawValue: word) else { return nil }
            return (Int(group(1)), kind, group(4).trimmingCharacters(in: .whitespaces), group(2))
        }
    }

    // MARK: What the voice is told

    /// Read by the voice on every turn while the run prepares.
    public var voiceContext: String {
        var lines = ["Agent run on this board, being prepared with the person. Nothing is sent before the person says go."]
        lines.append("Phase: \(phase.rawValue).")
        lines.append("Request: \(request)")
        if !goal.isEmpty { lines.append("Goal: \(goal)") }
        if !planReady { lines.append("The questions are still being prepared.") }
        if let pendingRequest {
            lines.append("The person asked for other work while this run is prepared: \"\(pendingRequest)\". You asked"
                         + " whether to drop this run for it or keep this one. Never send that work from here.")
        }
        lines += LoopVoice.context(self)
        if phase == .shape || phase == .dispatch {
            let change = changeLine
            if !change.isEmpty { lines.append("What will change. " + change) }
            lines.append("Size: \(size).")
            if !outOfScope.isEmpty { lines.append("Out of scope: " + outOfScope.joined(separator: "; ")) }
            if !steps.isEmpty { lines.append("Steps: \(steps.count), each ending in a check.") }
        }
        if phase == .shape || phase == .dispatch {
            if !assumptions.isEmpty { lines.append("Assumptions the person can correct: " + assumptions.joined(separator: "; ")) }
            switch builderCheck.status {
            case .running: lines.append("A builder check is reading the brief. A send does not wait for it; what it"
                                        + " finds after the send goes to the agent as notes.")
            case .failed, .timedOut: lines.append("The builder check did not finish. The brief goes as it is.")
            case .landed: lines.append("The builder check finished: \(builderCheck.theirs) question(s) for the person,"
                                       + " \(builderCheck.minor) stated as Bicycle's call.")
            case .none: break
            }
        }
        if phase == .shape {
            lines.append("Nothing is sent yet. The brief is on the card"
                         + (docID == nil ? "" : ", and in the document beside the card, where the person can edit it")
                         + ". When the person says to send it, it goes.")
        }
        if phase == .dispatch {
            lines.append("At Go. The brief is on the island" + (agent.isEmpty ? "" : " and goes to \(agent)")
                         + ". Bicycle asked the person to say back in one sentence what the work does; their"
                         + " explain-back, or go, sends it through the dispatch sheet.")
        }
        return lines.joined(separator: "\n")
    }

    /// One line per helper, numbered as on the island. A fact, never news: telling the person it finished is the announcer's.
    public func runningContext(work: WorkRun?, now: Date = Date()) -> String? {
        guard let helpers, phase == .sent else { return nil }
        let done = isDone(work)
        var lines = [done
            ? "Agent run on this board: the work finished. The run board on its island, numbered as there:"
            : "Agent run on this board: the work is running. The run board on its island, numbered as there:"]
        for helper in helpers.helpers {
            let name = helper.isMain ? "Main agent" : "Helper \(helper.number) (\(helper.task))"
            var line = "- \(name): \(AgentRunHelpers.stateWords(helper.state))"
            let doing = helper.now
            if !doing.isEmpty { line += ". Now: \(doing)" }
            if !helper.fileLine.isEmpty { line += ". Files: \(helper.fileLine)" }
            if !helper.decision.isEmpty { line += ". Decided: \(helper.decision)" }
            if !helper.proof.isEmpty { line += ". Proved by: \(helper.proof)" }
            lines.append(line + ". Time: \(helper.time(now: now)).")
        }
        lines.append("Asked about one helper, answer in one line from its row. Stop ends the whole run: one helper"
                     + " cannot be stopped alone. The person's words for a helper go to the main agent, which"
                     + " passes them on.")
        if done, let back {
            lines.append("Status, checked by Bicycle against git and the build, not taken from the agent: "
                         + back.chips.map { chip in
                             "\(chip.name) " + (chip.yes.map { $0 ? "yes" : "no" } ?? "unknown") + " (\(chip.detail))"
                         }.joined(separator: "; ") + ".")
            let flags = AgentRunBack.flags(self, back: back, rows: runRows)
            if !flags.isEmpty { lines.append("Flags: " + AgentRunBack.spokenFlags(flags).joined(separator: " ")) }
            // These are the agent's own verdicts.
            let verdicts = verdicts()
            if !verdicts.isEmpty {
                lines.append("The agent's verdict on each done-when check (its own words, with the evidence it named): "
                             + verdicts.enumerated().map { index, verdict in
                                 "Check \(index + 1) (\(verdict.check)): \(verdict.kind.rawValue)"
                                     + (verdict.evidence.isEmpty ? "" : ", \(verdict.evidence)")
                             }.joined(separator: "; ") + ".")
            }
            if let check = back.adversary {
                lines.append(check.status == .running
                    ? "A check is trying to break the change (\(check.current) of \(check.count))."
                    : check.status == .waiting
                    ? "Check \(check.current + 1) of \(check.count) starts when the work is back."
                    : "The check that tried to break the change ended: \(check.proved.count) failure(s) a run shows"
                        + (check.unproved > 0 ? ", \(check.unproved) dropped because no run showed them" : "") + ".")
            }
            let next = AgentRunBack.next(self, back: back).filter { !$0.approved }
            if !next.isEmpty {
                lines.append("Waiting for the person's yes, one at a time, with Approve on the island: "
                             + next.map(\.text).joined(separator: " "))
            }
            lines.append("Asked about it, say the state in plain words: what changed, what is built, merged and"
                         + " pushed, and what needs a yes. Done means the person saw it work. Do not say helper,"
                         + " subagent, orchestrator, dispatch or worktree.")
        }
        if let tell = tellHelper, tellLive(now: now), !done {
            let name = tell == 0 ? "the main agent" : "helper \(tell)"
            lines.append("The person pressed Tell it on \(name). Their next words are an instruction for this running"
                         + " work: send them to it as an addition to the request.")
        }
        return lines.joined(separator: "\n")
    }

    /// Inside `tellWindow`, and within the first person turn after the press.
    public func tellLive(now: Date = Date()) -> Bool {
        guard tellHelper != nil, let at = tellAt, now.timeIntervalSince(at) < Self.tellWindow else { return false }
        return tellHeardAt.map { now.timeIntervalSince($0) < Self.tellTurnGrace } ?? true
    }

    /// Say what will change in a sentence and ask for the one-sentence explain-back.
    public var goTask: String {
        var steps: [String] = []
        if !after.isEmpty { steps.append("Say in one short sentence what changes after the work: \(after)") }
        steps.append("Ask the person to say back in one sentence what the agent will do, or to say go to send it as"
                     + " it is. Nothing is sent yet.")
        return "The work is at Go. The island now shows the brief"
            + (agent.isEmpty ? ". " : " and the agent it goes to (\(agent)). ") + Self.inOneReply(steps)
    }

    static func inOneReply(_ steps: [String]) -> String {
        "Do every step below in this one reply, in order, in your own words. Do not stop before the last step.\n"
            + steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }
}

extension AgentRunSession: LoopPack {}

extension AgentRunSession: SavedBoardSession {
    public static let pack = "agent-run"

    public func idles(at now: Date) -> Bool { isLive && now.timeIntervalSince(lastActivity) >= Self.idleLimit }
}

/// The agent runs being prepared, by board.
public final class AgentRunStore: BoardSessionStore<AgentRunSession>, @unchecked Sendable {
    public static let shared = AgentRunStore()

    @discardableResult
    public func open(board: UUID, request: String, contractJSON: String? = nil) -> AgentRunSession {
        var session = AgentRunSession(board: board, request: request)
        if let contractJSON { session.applyContract(contractJSON) }
        put(session, board: board)
        return session
    }

    /// Reads the run record, which the app's lookups own; the store keeps no copy of it.
    private let workReader = Mutex<(@Sendable @MainActor (UUID) -> WorkRun?)?>(nil)

    public func setWorkReader(_ reader: @escaping @Sendable @MainActor (UUID) -> WorkRun?) {
        workReader.withLock { $0 = reader }
    }

    /// The run record behind the session: the one owner of whether the work runs or is done.
    @MainActor
    public func work(of session: AgentRunSession) -> WorkRun? {
        guard let id = session.workRunID, let read = workReader.withLock({ $0 }) else { return nil }
        return read(id)
    }
}

extension PresentationSkill {
    public static let workRequestSubject = "work-request"

    /// Never presents a research answer or writes a question's island: it opens only through the agent run loop.
    public var presentsWorkRequest: Bool { subjects.contains(Self.workRequestSubject) }
}

extension Decide {
/// Decided by a turn and applied when the turn is staged, so a turn decided twice changes the session once.
    public enum AgentRunStep: Sendable, Equatable, Codable {
        case open(request: String)
        /// `channel` is `.form` for a click on the island's form, `.typed` for a typed answer.
        case answer(question: String?, words: String, recommended: Bool,
                    channel: AgentRunSession.AnswerChannel = .voice)
        case fillMyself
        case park(question: String?)
        /// Kept as a new parked item; the question asked last stays asked.
        case parkIdea(String)
        case stressTest
        case note(String)
        /// Later words that change an answered question; the card asks which one stands.
        case later(question: String, words: String)
        case cancel
        /// Open questions take their recommendations. Applied only while the run is still at `from`.
        case go(from: AgentRunSession.Phase)
        /// Applied where the dispatch is sent, not when the turn is staged. From any phase before the send;
        /// open questions take Bicycle's picks (`takeAllForSend`).
        case dispatched(explainBack: String)
        case wait(LoopAnswer?)
        /// No plan yet, or no project folder (the chooser opens). Goes once it can; a cancelled chooser sends nothing.
        case sendPending
        case offTopic
        /// The voice asks once whether to drop the run for it.
        case otherWork(request: String)
        /// A new run opens on the request asked for after this one.
        case replace(request: String)
        /// A no to "drop the run for this other work?": the other work is forgotten.
        case keep
        case resume
        /// Self-fill ends, so the card and the voice context agree that the voice asks.
        case askNext

        public var isDispatched: Bool {
            if case .dispatched = self { return true }
            return false
        }

        public var traceName: String {
            switch self {
            case .open: "open"
            case let .answer(question, _, recommended, channel):
                "answer(\(question ?? "asked"),\(recommended ? "recommended" : "own")"
                    + (channel == .voice ? ")" : ",\(channel.rawValue))")
            case .fillMyself: "fill-myself"
            case let .park(question): "park(\(question ?? "asked"))"
            case .stressTest: "stress-test"
            case .note: "note"
            case let .later(question, _): "later(\(question))"
            case .parkIdea: "park-idea"
            case .cancel: "cancel"
            case let .go(from): "go(from:\(from.rawValue))"
            case .dispatched: "dispatched"
            case let .wait(answer): "wait(" + (answer.map { $0.id ?? "asked" } ?? "no-answer") + ")"
            case .sendPending: "send-pending"
            case .offTopic: "off-topic"
            case .otherWork: "other-work"
            case .replace: "replace"
            case .keep: "keep"
            case .resume: "resume"
            case .askNext: "ask-next"
            }
        }
    }
}
