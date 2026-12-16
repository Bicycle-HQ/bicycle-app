import Foundation
import Synchronization

// Brainstorm works out what to build before anything is built. Questions come from a frontier that tool-free
// quick-fill calls write, so the voice never waits for an agent.

public struct BrainstormSession: Sendable, Equatable, Codable {

    /// Where the loop is (`x-bicycle.phases` of the brainstorm contract).
    public enum Phase: String, Sendable, Equatable, CaseIterable, Codable {
        case look, why, frontier, playback, approaches, draft, check, approval, approved
        case handedOff = "handed_off"
    }

    public enum OpenedBy: String, Sendable, Equatable, Codable {
        /// Jev's `skill` pick.
        case explicit
        /// `agent_can_start` was under the ask cut.
        case routed
        case offer
    }

    public typealias Option = LoopOption
    public typealias Question = LoopQuestion
    public typealias Decision = LoopDecision

    public struct Fact: Sendable, Equatable, Codable {
        public var fact: String
        public var source: String
        public var ref: String

        public init(fact: String, source: String, ref: String = "") {
            self.fact = fact
            self.source = source
            self.ref = ref
        }
    }

    public struct Approach: Sendable, Equatable, Codable {
        public var id: String
        public var kind: String
        public var title: String
        public var summary: String
        public var givesUp: String
        public var effort: String

        public init(id: String, kind: String, title: String, summary: String, givesUp: String = "",
                    effort: String = "") {
            self.id = id
            self.kind = kind
            self.title = title
            self.summary = summary
            self.givesUp = givesUp
            self.effort = effort
        }
    }

    public struct Premise: Sendable, Equatable, Codable {
        public var premise: String
        public var check: String

        public init(premise: String, check: String = "") {
            self.premise = premise
            self.check = check
        }
    }

    public struct Fork: Sendable, Equatable, Codable {
        public var fork: String
        /// `evidence` or `taste`.
        public var needs: String

        public init(fork: String, needs: String) {
            self.fork = fork
            self.needs = needs
        }
    }

    public struct BuilderCheck: Sendable, Equatable, Codable {
        public enum Status: String, Sendable, Equatable, Codable { case none, running, landed, failed, skipped }
        public var runID: UUID?
        /// What the check made of its run's end, or that it was skipped; nil while it waits on the run.
        public var ended: Status?
        /// Running is read from the run coordinator; a run that ended unheard reads as failed.
        public var status: Status {
            ended ?? runID.map { LiveRuns.isLive($0) ? .running : .failed } ?? .none
        }
        /// Started, and its end not yet handled.
        public var isOpen: Bool { runID != nil && ended == nil }
        public var taskID: UUID?

        public init() {}
    }

    public struct FactRun: Sendable, Equatable, Codable {
        public var questionID: String
        public var runID: UUID
        public var taskID: UUID

        public init(questionID: String, runID: UUID, taskID: UUID) {
            self.questionID = questionID
            self.runID = runID
            self.taskID = taskID
        }
    }

    /// A choice the answers, the picked approach or the person's words already decide.
    public struct LeftItem: Sendable, Equatable, Codable {
        public var detail: String
        public var choice: String
        /// What decides it: a question id, `approach`, or the person's words.
        public var decidedBy: String

        public init(detail: String, choice: String, decidedBy: String = "") {
            self.detail = detail
            self.choice = choice
            self.decidedBy = decidedBy
        }
    }

    public var id = UUID()
    public var board: UUID
    /// The refill reads the person's turns from this time on.
    public var openedAt = Date()
    public var request: String
    public var openedBy: OpenedBy
    /// The builder check runs, and needs a project folder.
    public var buildsProject = true
    public var phase: Phase = .look
    public var planReady = false
    public var planFailed = false
    public var refillInFlight = false
    /// Another refill was asked for while one ran; it runs when that lands.
    public var refillPending = false
    /// The last open question closed while a refill follows; the send offer waits for the refill.
    public var sendOfferDue = false
    public var saidBack = ""
    public var whyAsked = ""
    public var whySaid = ""
    public var found: [Fact] = []
    public var hypothesis = ""
    public var hypothesisConfidence = 0.0
    public var predictsNextThree = false
    public var questions: [Question] = []
    /// The question a bare "yes" answers.
    public var askedID: String?
    public var stressTest = false
    /// The person fills the card themselves; the voice stops asking and the loop waits for Go.
    public var selfFill = false
    public var drafts: [String: String] = [:]
    public var waiting = false
    /// Send was asked before the loop could send; it goes once it can.
    public var sendPending = false
    public var stated: [Decision] = []
    public var notes: [String] = []
    public var approaches: [Approach] = []
    public var recommendedApproach = ""
    public var recommendedWhy = ""
    public var pickedApproach: String?
    /// From the plan's `design_figure`. The card draws it; the doc writes it as a list or a table.
    public var designFigure: LoopFigure?
    public var nonGoals: [String] = []
    public var premises: [Premise] = []
    public var actualHuman = ""
    public var assumptions: [String] = []
    public var killTest = ""
    public var killBy = ""
    public var openForks: [Fork] = []
    public var notVerified: [String] = []
    /// Details the answers already decide: sent to the builder, never asked.
    public var leftToBuilder: [LeftItem] = []
    public var builderCheck = BuilderCheck()
    public var factRuns: [FactRun] = []
    public var playbackConfirmed = false
    public var islandID: String?
    public var docID: String?
    /// The camera goes to the doc once per phase, so the person can pan away.
    public var docShownIn: Phase?
    /// Presented for the voice walk once; Esc by the person stands.
    public var presentedForWalk = false
    /// By heading, so an edit by the person is kept.
    public var docWritten: [String: String] = [:]
    public var personSections: [String: String] = [:]
    public var approvedVersion: Int?
    public var approvedAt: Date?
    /// `click` or `voice`.
    public var approvedBy: String?
    public var approvedMarkdown = ""
    public var designPath: String?
    public var writeFailed = false
    public var handedOffRun: UUID?
    public var paused = false
    public var otherTurns = 0
    public var lastActivity = Date()
    public var askedAt = Date()
    public var pendingRequest: String?
    // Hard cap on answered questions, from settings at open.
    public var questionCap = Decide.Thresholds.shipped.loopQuestionCap
    public var enoughAfter = Decide.Thresholds.shipped.loopEnoughAfter
    public var factRunsMax = 3
    public var builderQuestionsMax = 5
    public var phaseSections: [String: [String]] = [:]
    public var phaseLabels: [String: String] = [:]
    public var docSections: [String] = BrainstormSession.defaultDocSections

    public static let defaultDocSections = ["Intent", "What we found", "Decisions", "Approaches", "Shape", "Not doing",
                                            "Assumptions to check", "Kill or continue", "Left to the builder",
                                            "Open forks", "Open questions"]
    public static let otherTurnLimit = 2
    public static let idleLimit: TimeInterval = 30 * 60
    public static let fallbackQuestionID = "what-matters"
    /// The approaches are the card's last question; Go takes its recommendation like any field.
    public static let approachQuestionID = "approach"
    public static let builderPrefix = "b"

    public init(board: UUID, request: String, openedBy: OpenedBy) {
        self.board = board
        self.request = request
        self.openedBy = openedBy
    }

    public var isPreparing: Bool { phase != .handedOff }

    public var isLive: Bool { isPreparing && !paused }

    public static func resumes(_ words: String) -> Bool {
        let text = words.lowercased()
        let verbs = ["back to the", "continue the", "resume the", "pick up the", "carry on with the", "return to the"]
        let things = ["brainstorm", "design", "questions"]
        return verbs.contains { verb in things.contains { text.contains(verb + " " + $0) } }
    }

    /// The person's questions that change the build, not parked, whose dependencies are settled.
    public var askable: [Question] {
        let settled = Set(questions.filter { !$0.isOpen }.map(\.id))
        let known = Set(questions.map(\.id))
        return questions.filter { question in
            question.isPersons && (question.changesBuild || stressTest) && !question.parked
                && question.dependsOn.allSatisfy { settled.contains($0) || !known.contains($0) }
        }
    }

    public var openBuilderQuestions: [Question] {
        openQuestions.filter { $0.id.hasPrefix(Self.builderPrefix) && Int($0.id.dropFirst()) != nil }
    }

    /// Done when nothing is open, the plan predicts the next three answers, or at the hard cap.
    /// Builder check questions are always asked in the check and approval phases.
    public var nextQuestion: Question? {
        if phase == .check || phase == .approval { return openBuilderQuestions.first }
        // At the cap the open questions take Bicycle's picks when the brief is sent.
        if capReached { return nil }
        if !stressTest, predictsNextThree {
            // The project folder, empty-folder and approach questions are still asked.
            return openBuilderQuestions.first ?? openQuestions.first { $0.id == QuestionLoop.projectFolderID }
                ?? openQuestions.first { $0.id == QuestionLoop.newAppID }
                ?? openQuestions.first { $0.id == Self.approachQuestionID }
        }
        return openQuestions.first
    }

    public var factQuestions: [Question] { questions.filter { !$0.isPersons && $0.isOpen } }

    /// The card shows its form with Go, and typing turns on self-fill.
    public var isAsking: Bool { phase == .look || phase == .frontier }

    public var picked: Approach? { pickedApproach.flatMap { id in approaches.first { $0.id == id } } }

    public func approach(_ id: String) -> Approach? { approaches.first { $0.id == id } }

    public var topic: String {
        let text = saidBack.isEmpty ? request : saidBack
        let first = text.split(whereSeparator: { ".!?".contains($0) }).first.map(String.init) ?? text
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 60 ? String(trimmed.prefix(59)) + "…" : trimmed
    }

    // MARK: Changes

    public mutating func pick(_ id: String, option key: String) {
        guard let question = self.question(id), question.isOpen,
              let option = question.options.first(where: { $0.key == key || $0.title == key }) else { return }
        record(id, words: option.title, recommended: false, via: .voice)
    }

    public mutating func found(_ id: String, answer: String) {
        guard let index = questions.firstIndex(where: { $0.id == id && $0.isOpen }) else { return }
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        questions[index].answer = String(text.prefix(400))
        questions[index].answeredBy = "found"
        found.append(Fact(fact: questions[index].ask + " " + String(text.prefix(400)), source: "agent"))
    }

    public mutating func addBuilderQuestions(_ questions: [(ask: String, recommended: String)]) -> Int {
        // The prompt carries the card's questions; no text matching here.
        var added = 0
        for (index, item) in questions.prefix(builderQuestionsMax).enumerated() {
            let id = Self.builderPrefix + "\(index + 1)"
            guard question(id) == nil else { continue }
            self.questions.append(Question(id: id, ask: item.ask, recommended: item.recommended,
                                     why: "A builder would have to guess this."))
            added += 1
        }
        return added
    }

    public static func fold(_ text: String) -> String {
        String(text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " })
            .split(separator: " ").joined(separator: " ")
    }

    /// Merges by id: a settled question keeps its state; a new id asking a settled question is dropped.
    @discardableResult
    public mutating func apply(plan: [String: Any]) -> (added: Int, droppedSettled: Int) {
        func text(_ value: Any?) -> String {
            ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func texts(_ value: Any?) -> [String] {
            ((value as? [Any]) ?? []).map(text).filter { !$0.isEmpty }
        }
        if !text(plan["said_back"]).isEmpty { saidBack = text(plan["said_back"]) }
        if whyAsked.isEmpty, !text(plan["why_question"]).isEmpty { whyAsked = text(plan["why_question"]) }
        if let items = plan["found"] as? [[String: Any]] {
            for item in items {
                let fact = text(item["fact"])
                guard !fact.isEmpty, !found.contains(where: { $0.fact == fact }) else { continue }
                found.append(Fact(fact: fact, source: text(item["source"]), ref: text(item["ref"])))
            }
        }
        if let hypothesis = plan["hypothesis"] as? [String: Any] {
            if !text(hypothesis["text"]).isEmpty { self.hypothesis = text(hypothesis["text"]) }
            if let confidence = (hypothesis["confidence"] as? NSNumber)?.doubleValue { hypothesisConfidence = confidence }
        }
        if let predicts = plan["predicts_next_three"] as? Bool { predictsNextThree = predicts }
        var added = 0
        var dropped = 0
        let settledAsks = Set(questions.filter { !$0.isOpen }.map { Self.fold($0.ask) })
        // A new id with the same question as one on the card is the same question.
        let askedOnCard = Set(questions.filter(\.isOpen).map { Self.fold($0.ask) })
        let leftAsks = Set(leftToBuilder.map { Self.fold($0.detail) })
        var seen = Set(questions.map(\.id))
        for (index, item) in ((plan["frontier"] as? [[String: Any]]) ?? []).enumerated() {
            let ask = text(item["ask"])
            let recommended = text(item["recommended"])
            guard !ask.isEmpty, !recommended.isEmpty else { continue }
            var id = text(item["id"])
            if id == Self.approachQuestionID { continue }
            if let existing = questions.firstIndex(where: { $0.id == id }) {
                guard questions[existing].isOpen else { continue }
                questions[existing].ask = ask
                questions[existing].recommended = recommended
                questions[existing].why = text(item["why"])
                questions[existing].options = Self.options(item["options"])
                questions[existing].dependsOn = texts(item["depends_on"])
                questions[existing].setShow(item["show"])
                continue
            }
            if settledAsks.contains(Self.fold(ask)) || leftAsks.contains(Self.fold(ask)) { dropped += 1; continue }
            if askedOnCard.contains(Self.fold(ask)) { continue }
            if id.isEmpty || seen.contains(id) { id = "q\(questions.count + index + 1)" }
            seen.insert(id)
            var question = Question(id: id, ask: ask, recommended: recommended, why: text(item["why"]),
                                    options: Self.options(item["options"]), dependsOn: texts(item["depends_on"]),
                                    owner: text(item["owner"]) == "agent" ? "agent" : "person",
                                    changesBuild: (item["changes_build"] as? Bool) ?? true)
            question.setShow(item["show"])
            if item["before_start"] as? Bool == true { question.asksBeforeStart = true }
            questions.append(question)
            added += 1
        }
        for item in (plan["decisions"] as? [[String: Any]]) ?? [] {
            let what = text(item["what"])
            guard !what.isEmpty, !stated.contains(where: { $0.what == what }) else { continue }
            stated.append(Decision(what: what, why: text(item["why"]), by: "stated"))
        }
        let newApproaches: [Approach] = ((plan["approaches"] as? [[String: Any]]) ?? []).compactMap { item in
            let id = text(item["id"])
            let title = text(item["title"])
            guard !id.isEmpty, !title.isEmpty else { return nil }
            return Approach(id: id, kind: text(item["kind"]), title: title, summary: text(item["summary"]),
                            givesUp: text(item["gives_up"]), effort: text(item["effort"]))
        }
        if !newApproaches.isEmpty, pickedApproach == nil {
            approaches = Array(newApproaches.prefix(3))
            recommendedApproach = text(plan["recommended_approach"])
            recommendedWhy = text(plan["recommended_why"])
            var figures: [String: LoopFigure] = [:]
            for item in (plan["approaches"] as? [[String: Any]]) ?? [] {
                if let figure = LoopFigure.parse(item["figure"]) { figures[text(item["id"])] = figure }
            }
            askApproach(figures: figures)
        }
        // A later fill that draws none keeps the one already drawn.
        if let figure = LoopFigure.parse(plan["design_figure"], maxNodes: Self.designFigureNodeCap) {
            designFigure = figure
        }
        if let index = questions.firstIndex(where: { $0.id == Self.approachQuestionID && $0.isOpen }) {
            let last = questions.remove(at: index)
            questions.append(last)
        }
        let goals = texts(plan["non_goals"])
        if !goals.isEmpty { nonGoals = goals }
        let premises: [Premise] = ((plan["premises"] as? [[String: Any]]) ?? []).compactMap { item in
            let premise = text(item["premise"])
            return premise.isEmpty ? nil : Premise(premise: premise, check: text(item["check"]))
        }
        if !premises.isEmpty { self.premises = premises }
        if !text(plan["actual_human"]).isEmpty { actualHuman = text(plan["actual_human"]) }
        let assumptions = texts(plan["assumptions"])
        if !assumptions.isEmpty { self.assumptions = assumptions }
        if let kill = plan["kill_test"] as? [String: Any], !text(kill["test"]).isEmpty {
            killTest = text(kill["test"])
            killBy = text(kill["by_date"])
        }
        let forks: [Fork] = ((plan["open_forks"] as? [[String: Any]]) ?? []).compactMap { item in
            let fork = text(item["fork"])
            return fork.isEmpty ? nil : Fork(fork: fork, needs: text(item["needs"]) == "taste" ? "taste" : "evidence")
        }
        if !forks.isEmpty { openForks = forks }
        for fact in texts(plan["not_verified"]) where !notVerified.contains(fact) { notVerified.append(fact) }
        for item in (plan["left_to_builder"] as? [[String: Any]]) ?? [] {
            leave(LeftItem(detail: text(item["detail"]), choice: text(item["choice"]), decidedBy: text(item["decided_by"])))
        }
        return (added, dropped)
    }

    static func options(_ value: Any?) -> [Option] { Array(LoopOption.parse(value).prefix(4)) }

    public mutating func leave(_ item: LeftItem) {
        guard !item.detail.isEmpty, !item.choice.isEmpty,
              !leftToBuilder.contains(where: { Self.fold($0.detail) == Self.fold(item.detail) }) else { return }
        leftToBuilder.append(item)
    }

    public var answeredQuestions: [Question] {
        questions.filter { $0.isPersons && $0.answer != nil }
    }

    public static let designFigureNodeCap = 10

    /// The plan's `design_figure`, else the picked approach's. Not the recommended one: the approach question draws it.
    public var shownDesignFigure: LoopFigure? {
        if let designFigure { return designFigure }
        guard let picked = pickedApproach, let options = question(Self.approachQuestionID)?.options else { return nil }
        return options.first { $0.key == picked }?.figure
    }

    mutating func askApproach(figures: [String: LoopFigure]) {
        if let index = questions.firstIndex(where: { $0.id == Self.approachQuestionID }) {
            guard questions[index].isOpen else { return }
            questions.remove(at: index)
        }
        let recommended = approach(recommendedApproach)?.title ?? approaches.first?.title ?? ""
        guard !recommended.isEmpty else { return }
        var question = Question(id: Self.approachQuestionID, ask: "Which approach should we take?",
                                recommended: recommended, why: recommendedWhy,
                                options: approaches.map { LoopOption(key: $0.id, title: $0.title, detail: $0.summary,
                                                                     figure: figures[$0.id]) })
        question.setShow("diagram")
        questions.append(question)
    }

    public mutating func applyContract(_ contractJSON: String) {
        guard let contract = (try? JSONSerialization.jsonObject(with: Data(contractJSON.utf8))) as? [String: Any],
              let block = contract[PresentationSkill.Presentation.key] as? [String: Any] else { return }
        if let phases = block["phases"] as? [String: [String]] { phaseSections = phases }
        if let labels = block["phase_labels"] as? [String: String] { phaseLabels = labels }
        if let sections = block["doc_sections"] as? [String], !sections.isEmpty { docSections = sections }
        if let runs = (block["fact_runs_max"] as? NSNumber)?.intValue { factRunsMax = runs }
        if let check = block["builder_check"] as? [String: Any],
           let most = (check["max_questions"] as? NSNumber)?.intValue { builderQuestionsMax = most }
    }

    /// The voice turn runs it on a copy; the app on the stored session. Side-effect steps change nothing here.
    public mutating func take(_ step: Decide.BrainstormStep) {
        // Any step ends a wait; a turn about something else does not.
        switch step {
        case .wait, .offTopic: break
        default: waiting = false
        }
        switch step {
        case let .answer(question, words, recommended, channel):
            if phase == .why, question == nil || question == askedID {
                let said = words.trimmingCharacters(in: .whitespacesAndNewlines)
                if whySaid.isEmpty, !said.isEmpty { whySaid = said }
            } else if phase == .why, let question {
                // A card answer during the why: the words stand for the why.
                record(question, words: words, recommended: recommended, via: channel)
                let said = words.trimmingCharacters(in: .whitespacesAndNewlines)
                if whySaid.isEmpty, !said.isEmpty { whySaid = said }
            } else if phase == .playback, question == nil, askedID == nil {
                playbackConfirmed = true
            } else {
                record(question, words: words, recommended: recommended, via: channel)
            }
        case let .pick(question, option):
            pick(question ?? askedID ?? "", option: option)
            paused = false
        case let .pickApproach(id):
            if approach(id) != nil, pickedApproach == nil || phase == .approaches { pickedApproach = id }
            paused = false
        case let .park(question):
            park(question)
        case let .parkIdea(words):
            parkIdea(words)
        case .go:
            takeDrafts()
            takeRecommendations()
            selfFill = false
        case let .wait(answer):
            hold(answer)
        case .send:
            takeAllForSend()
        case .sendPending:
            sendPending = true
        case .stressTest:
            stressTest = true
            if phase == .playback, openQuestions.first != nil { phase = .frontier }
        case let .note(words):
            if stated.last?.what != words { stated.append(Decision(what: words, by: "person")) }
            notes.append(words)
        case .playbackConfirmed:
            playbackConfirmed = true
        case .askNext:
            selfFill = false
        case .resume:
            paused = false
        case let .otherWork(request):
            pendingRequest = request
        case .keep:
            pendingRequest = nil
        case .open, .cancel, .approve, .offTopic, .replace:
            break
        }
        advance()
    }

    /// Idempotent.
    public mutating func advance() {
        let before = phase
        // The approach answer picks the named approach, else the recommended one.
        if pickedApproach == nil, let answer = question(Self.approachQuestionID)?.answer {
            pickedApproach = approaches.first { QuestionLoop.fold($0.title) == QuestionLoop.fold(answer) }?.id
                ?? (approach(recommendedApproach) != nil ? recommendedApproach : approaches.first?.id)
        }
        switch phase {
        case .look:
            if planReady { phase = whyAsked.isEmpty ? .frontier : .why }
        case .why:
            if !whySaid.isEmpty { phase = .frontier }
        case .frontier:
            // When the questions stop, stay here and offer to send the doc.
            // Playback, approaches and approval come only when the person asks.
            break
        case .playback:
            if playbackConfirmed { phase = .approaches }
        case .approaches:
            if pickedApproach != nil { phase = .draft }
        case .draft:
            if builderCheck.status != .none { phase = .check }
        case .check:
            if [.landed, .failed, .skipped].contains(builderCheck.status), openBuilderQuestions.isEmpty, !waiting {
                phase = .approval
            }
        case .approval:
            if approvedVersion != nil { phase = .approved }
        case .approved, .handedOff:
            break
        }
        askedID = phase == .why ? nil : nextQuestion?.id
        if phase != before { askedAt = Date() }
    }

    // MARK: What the voice is told

    public var voiceContext: String {
        var lines = ["Brainstorm on this board: working out with the person what to build. Nothing is built or sent"
                     + " here. \"Sounds good\" or \"yes\" is not approval of the design doc: only an explicit approval"
                     + " of the written doc counts."]
        lines.append("Phase: \(phase.rawValue).")
        lines.append("Request: \(request)")
        if !saidBack.isEmpty { lines.append("What the person wants, said back: \(saidBack)") }
        if !planReady { lines.append("The questions are still being prepared.") }
        if !whySaid.isEmpty { lines.append("Why, in the person's words: \(whySaid)") }
        if phase == .why, !whyAsked.isEmpty { lines.append("The open question about the purpose: \(whyAsked)") }
        if let pendingRequest {
            lines.append("The person asked for other work while this brainstorm runs: \"\(pendingRequest)\". You asked"
                         + " whether to drop the brainstorm for it. Never send that work from here.")
        }
        lines += LoopVoice.context(self)
        if !approaches.isEmpty {
            lines.append("Approaches:\n" + approaches.map {
                "- \($0.id) \($0.title) (\($0.kind)): \($0.summary)" + ($0.id == recommendedApproach ? " Recommended." : "")
            }.joined(separator: "\n"))
        }
        if let picked { lines.append("Approach picked: \(picked.title).") }
        if !personSections.isEmpty {
            lines.append("The person edited these doc sections; their text stands: "
                         + personSections.keys.sorted().joined(separator: ", ") + ".")
        }
        switch phase {
        case .frontier where questionsDone:
            lines.append(questionsDoneLine)
        case .draft, .check:
            lines.append("The design doc is on the board. The person can edit it.")
        case .approval:
            lines.append("Waiting for the person to approve the design doc, in words or with the Approve button.")
        case .approved:
            lines.append("The design doc is approved" + (designPath.map { " and saved at \($0)" } ?? "")
                         + ". Ask whether to send it to the agent run now.")
        default:
            break
        }
        return lines.joined(separator: "\n")
    }

    // The frontier asks no more; the brainstorm waits at its card for a send.
    public var questionsDone: Bool {
        phase == .frontier && planReady && nextQuestion == nil && !selfFill && !waiting
    }

    var questionsDoneLine: String {
        "The questions are done: what is on the card is enough to start. Do not walk the person through a playback,"
            + " the approaches or an approval: the design doc goes to a background agent when they say to send it."
            + " If they ask what you have so far, play it back in short chunks (" + playbackParts.joined(separator: ". ")
            + "). If they ask about the approaches, name them and recommend one."
    }

    /// The camera goes to the doc when the voice task names it and no loop question is asked.
    public var pointsAtDoc: Bool {
        guard docID != nil, !waiting, nextQuestion == nil else { return false }
        return [.draft, .check, .approval, .approved].contains(phase)
    }

    public var nextTask: String {
        if waiting { return LoopVoice.waitLine }
        switch phase {
        case .look:
            return planReady ? "" : "Say the questions are still being prepared."
        case .why:
            return "Ask this one open question, with no options and no recommendation: \(whyAsked)"
        case .frontier, .check:
            if selfFill, isAsking { return LoopVoice.selfFillWait }
            if let next = nextQuestion { return LoopVoice.ask(next) }
            if phase == .check { return "Say that a builder check is reading the doc. Nothing is needed from the person yet." }
            if questionsDone { return LoopVoice.questionsDoneWait }
            return playbackTask
        case .playback:
            return playbackTask
        case .approaches:
            if approaches.isEmpty { return "Say that the approaches are being prepared." }
            return "Name the approaches in one sentence each"
                + (recommendedApproach.isEmpty ? "" : ", recommend \(approach(recommendedApproach)?.title ?? recommendedApproach)"
                   + (recommendedWhy.isEmpty ? "" : " (\(recommendedWhy))"))
                + ", and ask which one to take. They are on the island as cards."
        case .draft:
            if let next = nextQuestion { return LoopVoice.ask(next) }
            return "Say that the design doc is on the board and the person can edit it."
        case .approval:
            return "Ask the person to read the design doc and approve it, in words or with the Approve button."
        case .approved:
            return "Say where the design doc is saved" + (designPath.map { " (\($0))" } ?? "")
                + ". " + LoopVoice.askToSend
        case .handedOff:
            return ""
        }
    }

    public var playbackTask: String {
        "Play back what you have in two or three short sentences (" + playbackParts.joined(separator: ". ")
            + "). Say which parts are the person's words and which are your calls. Ask if it is right."
    }

    var playbackParts: [String] {
        var parts: [String] = []
        if !whySaid.isEmpty { parts.append("why, in their words: \(whySaid)") }
        let mine = decisions.filter(\.isMine).map(\.what)
        let theirs = decisions.filter { !$0.isMine }.map(\.what)
        if !theirs.isEmpty { parts.append("their decisions: " + theirs.joined(separator: "; ")) }
        if !mine.isEmpty { parts.append("your own calls, to correct: " + mine.joined(separator: "; ")) }
        return parts
    }
}

extension BrainstormSession: LoopPack {}

extension BrainstormSession: SavedBoardSession {
    public static let pack = "brainstorm"

    public func idles(at now: Date) -> Bool { isLive && now.timeIntervalSince(lastActivity) >= Self.idleLimit }
}

public final class BrainstormStore: BoardSessionStore<BrainstormSession>, @unchecked Sendable {
    public static let shared = BrainstormStore()

    public func session(task taskID: UUID) -> BrainstormSession? {
        first { $0.builderCheck.taskID == taskID || $0.factRuns.contains { $0.taskID == taskID } }
    }

    @discardableResult
    public func open(board: UUID, request: String, by: BrainstormSession.OpenedBy,
                     contractJSON: String? = nil) -> BrainstormSession {
        var session = BrainstormSession(board: board, request: request, openedBy: by)
        if let contractJSON { session.applyContract(contractJSON) }
        put(session, board: board)
        return session
    }
}

extension PresentationSkill {
    // Pack subjects.
    public static let brainstormSubject = "brainstorm"
    public static let decisionSubject = "decision"

    /// Opens only through its loop and never presents an answer.
    public var presentsBrainstorm: Bool { subjects.contains(Self.brainstormSubject) }

    public var presentsLoop: Bool { presentsWorkRequest || presentsBrainstorm || presentsDecision }

    public var loopName: String {
        presentsBrainstorm ? "brainstorm" : presentsDecision ? "decision" : "work-request"
    }
}

extension Decide {
    /// Decided by a turn, applied by the app when the turn is staged.
    public enum BrainstormStep: Sendable, Equatable, Codable {
        /// A board with no project folder asks for one first when `buildsProject`.
        case open(request: String, by: BrainstormSession.OpenedBy, buildsProject: Bool = true)
        /// During `why`, the words are the why. `channel`: `.form` for a card click, `.typed` for typed.
        case answer(question: String?, words: String, recommended: Bool,
                    channel: QuestionLoop.Channel = .voice)
        case go
        case pick(question: String?, option: String)
        case pickApproach(String)
        case park(question: String?)
        /// Parked as a new item; the question asked last stays asked.
        case parkIdea(String)
        case stressTest
        case note(String)
        case cancel
        /// With `build`, the approved doc goes to an agent run at once.
        case approve(by: String, build: Bool = false)
        /// Send the brief now, in any phase. Open questions take Bicycle's picks.
        case send(by: String)
        case wait(LoopAnswer?)
        /// Send asked before the loop could send; a cancelled folder chooser sends nothing.
        case sendPending
        case offTopic
        case otherWork(request: String)
        case replace(request: String)
        /// A no to "drop the brainstorm for this other work?".
        case keep
        case resume
        case playbackConfirmed
        /// Ends self-fill, so the card and the voice context agree that the voice asks.
        case askNext

        public var traceName: String {
            switch self {
            case let .open(_, by, builds): "open(\(by.rawValue)" + (builds ? ")" : ",no-build)")
            case let .answer(question, _, recommended, channel):
                "answer(\(question ?? "asked"),\(recommended ? "recommended" : "own")"
                    + (channel == .voice ? ")" : ",\(channel.rawValue))")
            case .go: "go"
            case let .pick(question, option): "pick(\(question ?? "asked"),\(option))"
            case let .pickApproach(id): "pick-approach(\(id))"
            case let .park(question): "park(\(question ?? "asked"))"
            case .stressTest: "stress-test"
            case .note: "note"
            case .parkIdea: "park-idea"
            case .cancel: "cancel"
            case let .approve(by, build): "approve(\(by)" + (build ? ",build)" : ")")
            case let .send(by): "send(\(by))"
            case let .wait(answer): "wait(" + (answer.map { $0.id ?? "asked" } ?? "no-answer") + ")"
            case .sendPending: "send-pending"
            case .offTopic: "off-topic"
            case .otherWork: "other-work"
            case .replace: "replace"
            case .keep: "keep"
            case .resume: "resume"
            case .playbackConfirmed: "playback-confirmed"
            case .askNext: "ask-next"
            }
        }
    }
}
