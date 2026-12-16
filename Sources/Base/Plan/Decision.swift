import Foundation
import Synchronization

// Decide pack: the person picks one of two or three options, each walked through one small case, then an
// options-by-criteria table with one recommendation. On a yes, each option runs as a read-only experiment step.

public struct DecisionSession: Sendable, Equatable, Codable {

    /// `x-bicycle.phases` of the decide contract.
    public enum Phase: String, Sendable, Equatable, CaseIterable, Codable {
        case criteria, compare, running, results, picked
        case handedOff = "handed_off"
    }

    public enum OpenedBy: String, Sendable, Equatable, Codable {
        /// Jev's `skill` pick.
        case explicit
        /// A brainstorm fork that needs evidence.
        case fork
    }

    public struct Number: Sendable, Equatable, Codable {
        public var name: String
        public var value: Double
        public var unit: String
        public init(name: String, value: Double, unit: String) {
            self.name = name
            self.value = value
            self.unit = unit
        }
    }

    public struct Option: Sendable, Equatable, Codable {
        public var id: String
        public var title: String
        public var summary: String
        public var onCase: String
        public var givesUp: String
        /// `easy` or `hard`.
        public var undo: String
        public var undoWhy: String
        public var effort: String
        public var experiment: String

        public init(id: String, title: String, summary: String = "", onCase: String = "", givesUp: String = "",
                    undo: String = "easy", undoWhy: String = "", effort: String = "", experiment: String = "") {
            self.id = id
            self.title = title
            self.summary = summary
            self.onCase = onCase
            self.givesUp = givesUp
            self.undo = undo
            self.undoWhy = undoWhy
            self.effort = effort
            self.experiment = experiment
        }
    }

    public struct Criterion: Sendable, Equatable, Codable {
        public var id: String
        public var name: String
        public var rank: Int
        public var why: String
        /// `case`, `project`, `doc`, `measured` or `general`.
        public var sourceKind: String
        public var sourceRef: String

        public init(id: String, name: String, rank: Int, why: String = "", sourceKind: String = "general",
                    sourceRef: String = "") {
            self.id = id
            self.name = name
            self.rank = rank
            self.why = why
            self.sourceKind = sourceKind
            self.sourceRef = sourceRef
        }
    }

    public struct Cell: Sendable, Equatable, Codable {
        public var option: String
        public var criterion: String
        public var value: String
        public var evidence: String
        public var measured = false

        public init(option: String, criterion: String, value: String, evidence: String = "", measured: Bool = false) {
            self.option = option
            self.criterion = criterion
            self.value = value
            self.evidence = evidence
            self.measured = measured
        }
    }

    public struct Flip: Sendable, Equatable, Codable {
        public var condition: String
        public var variable: String
        public var unit: String
        public var now: Double?
        public var at: Double?
        public var below: String
        public var above: String

        public init(condition: String, variable: String = "", unit: String = "", now: Double? = nil,
                    at: Double? = nil, below: String = "", above: String = "") {
            self.condition = condition
            self.variable = variable
            self.unit = unit
            self.now = now
            self.at = at
            self.below = below
            self.above = above
        }

        public var hasNumber: Bool { at != nil && !below.isEmpty && !above.isEmpty }

        public func best(at value: Double) -> String? {
            guard let at, !below.isEmpty, !above.isEmpty else { return nil }
            return value < at ? below : above
        }

        /// Half the flip value, the value now, the flip value, and 1.5× it, in order.
        public var points: [(value: Double, best: String)] {
            guard let at, hasNumber else { return [] }
            var values = [at * 0.5, at, at * 1.5]
            if let now { values.append(now) }
            var seen = Set<Double>()
            return values.filter { $0 >= 0 && seen.insert($0).inserted }.sorted()
                .compactMap { value in best(at: value).map { (value, $0) } }
        }
    }

    public struct Experiment: Sendable, Equatable, Codable {
        public enum Status: String, Sendable, Equatable, Codable { case running, done, failed }
        public var option: String
        public var stepID: String
        public var status: Status = .running
        public var summary = ""

        public init(option: String, stepID: String) {
            self.option = option
            self.stepID = stepID
        }
    }

    public var id = UUID()
    public var board: UUID
    public var request: String
    public var openedBy: OpenedBy
        /// The pick returns to it.
    public var forkOf: UUID?
    public var phase: Phase = .criteria
    public var planReady = false
    public var planFailed = false
    public var fillInFlight = false
    public var fillPending = false
    public var spokenGist = ""
    public var question = ""
    public var owner = "the person"
    public var caseSetup = ""
    public var numbers: [Number] = []
    public var options: [Option] = []
    public var criteria: [Criterion] = []
    public var criteriaConfirmed = false
    /// For the refill.
    public var criteriaNotes: [String] = []
    public var cells: [Cell] = []
    public var recommended = ""
    public var recommendedWhy = ""
    public var givesUp = ""
    public var flip: Flip?
    public var outcomeCheck = ""
    public var outcomeBy = ""
    public var runnable = false
    public var questions: [String] = []
    public var sources: [String] = []
    public var notVerified: [String] = []
    /// In the order asked (`x-bicycle.decide_layers`).
    public var layersShown: [String] = []
    public var layerOrder = ["evidence", "for-customer"]
    public var layerInFlight: String?
    public var customerSummary = ""
    public var customerPoints: [String] = []
    public var workflowID: UUID?
    public var experiments: [Experiment] = []
    public var runFailed = false
    public var flipDrawn = false
    public var picked: String?
    /// `person` or `recommended`.
    public var pickedBy: String?
    public var pickWords = ""
    public var pickedAt: Date?
    public var loggedPath: String?
    public var logFailed = false
    public var handedOffRun: UUID?
    public var islandID: String?
    public var paused = false
    public var otherTurns = 0
    public var lastActivity = Date()
    public var phaseSections: [String: [String]] = [:]
    public var phaseLabels: [String: String] = [:]

    public static let otherTurnLimit = 2
    public static let idleLimit: TimeInterval = 30 * 60
    public static let pickStepID = "pick"

    public init(board: UUID, request: String, openedBy: OpenedBy, forkOf: UUID? = nil) {
        self.board = board
        self.request = request
        self.openedBy = openedBy
        self.forkOf = forkOf
    }

    public var isPreparing: Bool { phase != .handedOff }

    public var isLive: Bool { isPreparing && !paused }

    /// Decide reads the reply (one owner) and the app answers the workflow step.
    public var awaitsPickInWorkflow: Bool { phase == .results && workflowID != nil && picked == nil }

    public static func resumes(_ words: String) -> Bool {
        let text = words.lowercased()
        let verbs = ["back to the", "continue the", "resume the", "pick up the", "return to the"]
        let things = ["decision", "options", "trade-off", "trade off", "comparison"]
        return verbs.contains { verb in things.contains { text.contains(verb + " " + $0) } }
    }

    public func option(_ id: String) -> Option? { options.first { $0.id == id } }

    public var ranked: [Criterion] { criteria.sorted { $0.rank < $1.rank } }

    public func cell(_ option: String, _ criterion: String) -> Cell? {
        cells.first { $0.option == option && $0.criterion == criterion }
    }

    public var nextLayer: String? { layerOrder.first { !layersShown.contains($0) } }

    public var topic: String {
        let text = question.isEmpty ? request : question
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 60 ? String(trimmed.prefix(59)) + "…" : trimmed
    }

    /// Id or title, case-insensitive. For sheet answers; spoken replies go through Jev.
    public func matchOption(_ text: String) -> Option? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: .punctuationCharacters)
        if let exact = options.first(where: { $0.id.caseInsensitiveCompare(words) == .orderedSame }) { return exact }
        let lowered = words.lowercased()
        let hits = options.filter { lowered.contains($0.title.lowercased()) || lowered.hasPrefix("option \($0.id.lowercased())") }
        return hits.count == 1 ? hits[0] : nil
    }

    // MARK: Changes

    /// The case and option ids stay once set; a pick is never changed.
    public mutating func apply(plan: [String: Any]) {
        func text(_ value: Any?) -> String {
            ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func texts(_ value: Any?) -> [String] {
            ((value as? [Any]) ?? []).map(text).filter { !$0.isEmpty }
        }
        func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
        if !text(plan["spoken_gist"]).isEmpty { spokenGist = text(plan["spoken_gist"]) }
        if !text(plan["question"]).isEmpty { question = text(plan["question"]) }
        if !text(plan["owner"]).isEmpty { owner = text(plan["owner"]) }
        if let item = plan["case"] as? [String: Any], caseSetup.isEmpty || !planReady {
            if !text(item["setup"]).isEmpty { caseSetup = text(item["setup"]) }
            numbers = ((item["numbers"] as? [[String: Any]]) ?? []).compactMap { number in
                guard let value = (number["value"] as? NSNumber)?.doubleValue, !text(number["name"]).isEmpty else { return nil }
                return Number(name: text(number["name"]), value: value, unit: text(number["unit"]))
            }
        }
        let newOptions: [Option] = ((plan["options"] as? [[String: Any]]) ?? []).compactMap { item in
            let id = text(item["id"]).uppercased()
            let title = text(item["title"])
            guard !id.isEmpty, !title.isEmpty else { return nil }
            return Option(id: id, title: title, summary: text(item["summary"]), onCase: text(item["on_case"]),
                          givesUp: text(item["gives_up"]), undo: text(item["undo"]) == "hard" ? "hard" : "easy",
                          undoWhy: text(item["undo_why"]), effort: text(item["effort"]),
                          experiment: text(item["experiment"]))
        }
        if newOptions.count >= 2 {
            if options.isEmpty {
                options = Array(newOptions.prefix(3))
            } else {
                for option in newOptions {
                    if let index = options.firstIndex(where: { $0.id == option.id }) { options[index] = option }
                }
            }
        }
        let newCriteria: [Criterion] = ((plan["criteria"] as? [[String: Any]]) ?? []).enumerated().compactMap { index, item in
            let name = text(item["name"])
            guard !name.isEmpty else { return nil }
            let source = item["source"] as? [String: Any] ?? [:]
            let id = text(item["id"]).isEmpty ? "c\(index + 1)" : text(item["id"])
            return Criterion(id: id, name: name, rank: (item["rank"] as? NSNumber)?.intValue ?? index + 1,
                             why: text(item["why"]), sourceKind: text(source["kind"]).isEmpty ? "general" : text(source["kind"]),
                             sourceRef: text(source["ref"]))
        }
        if newCriteria.count >= 2 { criteria = Array(newCriteria.prefix(6)) }
        let newCells: [Cell] = ((plan["scores"] as? [[String: Any]]) ?? []).compactMap { item in
            let option = text(item["option"]).uppercased()
            let criterion = text(item["criterion"])
            let value = text(item["value"])
            guard !option.isEmpty, !criterion.isEmpty, !value.isEmpty else { return nil }
            return Cell(option: option, criterion: criterion, value: value, evidence: text(item["evidence"]))
        }
        if !newCells.isEmpty {
            let measured = cells.filter(\.measured)
            cells = newCells.map { cell in
                measured.first { $0.option == cell.option && $0.criterion == cell.criterion && !cell.evidence.contains("measured") } ?? cell
            }
        }
        if let item = plan["recommendation"] as? [String: Any], picked == nil {
            let option = text(item["option"]).uppercased()
            if self.option(option) != nil {
                recommended = option
                recommendedWhy = text(item["why"])
            }
        }
        if !text(plan["gives_up"]).isEmpty { givesUp = text(plan["gives_up"]) }
        if let item = plan["flips_if"] as? [String: Any], !text(item["condition"]).isEmpty {
            flip = Flip(condition: text(item["condition"]), variable: text(item["variable"]), unit: text(item["unit"]),
                        now: number(item["now"]), at: number(item["at"]), below: text(item["below"]).uppercased(),
                        above: text(item["above"]).uppercased())
        }
        if let item = plan["outcome"] as? [String: Any], !text(item["check"]).isEmpty {
            outcomeCheck = text(item["check"])
            outcomeBy = text(item["by_date"])
        }
        if let runs = plan["runnable"] as? Bool { runnable = runs && options.contains { !$0.experiment.isEmpty } }
        if let item = plan["customer_version"] as? [String: Any], !text(item["summary"]).isEmpty {
            customerSummary = text(item["summary"])
            customerPoints = texts(item["points"])
        }
        let asked = texts(plan["questions"])
        if !asked.isEmpty { questions = Array(asked.prefix(5)) }
        for source in texts(plan["sources"]) where !sources.contains(source) { sources.append(source) }
        for fact in texts(plan["not_verified"]) where !notVerified.contains(fact) { notVerified.append(fact) }
    }

    /// `Summary: …` and `<criterion id>: value | evidence` lines. Measured values are marked.
    public mutating func applyExperiment(option: String, report: String?) {
        guard let index = experiments.firstIndex(where: { $0.option == option }) else { return }
        guard let report, !report.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            experiments[index].status = .failed
            return
        }
        experiments[index].status = .done
        let ids = Set(criteria.map(\.id))
        for raw in report.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "-*• "))
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let rest = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key.lowercased() == "summary" {
                experiments[index].summary = String(rest.prefix(300))
                continue
            }
            guard ids.contains(key), !rest.isEmpty else { continue }
            let parts = rest.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            let evidence = parts.count > 1 ? parts[1] : ""
            guard !parts[0].isEmpty, !evidence.lowercased().hasPrefix("not measured") else { continue }
            let cell = Cell(option: option, criterion: key, value: String(parts[0].prefix(80)),
                            evidence: String(evidence.prefix(200)), measured: true)
            if let at = cells.firstIndex(where: { $0.option == option && $0.criterion == key }) {
                cells[at] = cell
            } else {
                cells.append(cell)
            }
        }
        if experiments[index].summary.isEmpty {
            experiments[index].summary = String(report.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        }
    }

    public var experimentsSettled: Bool {
        !experiments.isEmpty && experiments.allSatisfy { $0.status != .running }
    }

    /// The quit ended the workflow: an experiment still running is ended by it; finished results stay.
    public mutating func endExperimentsByQuit() {
        for index in experiments.indices where experiments[index].status == .running {
            experiments[index].status = .failed
            experiments[index].summary = "Stopped when Bicycle quit."
        }
        workflowID = nil
        if phase == .running { phase = .results }
    }

    public mutating func applyContract(_ contractJSON: String) {
        guard let contract = (try? JSONSerialization.jsonObject(with: Data(contractJSON.utf8))) as? [String: Any],
              let block = contract[PresentationSkill.Presentation.key] as? [String: Any] else { return }
        if let phases = block["phases"] as? [String: [String]] { phaseSections = phases }
        if let labels = block["phase_labels"] as? [String: String] { phaseLabels = labels }
        if let layers = block["decide_layers"] as? [String], !layers.isEmpty { layerOrder = layers }
    }

    /// Steps with side effects change nothing here.
    public mutating func take(_ step: Decide.DecisionStep) {
        switch step {
        case .confirmCriteria:
            criteriaConfirmed = true
            if phase == .criteria, planReady { phase = .compare }
        case let .changeCriteria(words):
            criteriaNotes.append(words)
        case let .pick(option, by, words):
            guard self.option(option) != nil, picked == nil else { return }
            picked = option
            pickedBy = by
            pickWords = words
            pickedAt = Date()
            phase = .picked
            paused = false
        case let .layer(id):
            if !layersShown.contains(id) { layersShown.append(id) }
        case .resume:
            paused = false
        case .open, .runOptions, .whatIf, .handOff, .cancel, .offTopic:
            break
        }
    }

    // MARK: What the voice is told

    public var voiceContext: String {
        var lines = ["Decide on this board: the person picks one of the options. A recommendation is not approval:"
                     + " the person picks. Nothing is built or sent here."]
        lines.append("Phase: \(phase.rawValue).")
        lines.append("Decision: \(question.isEmpty ? request : question)")
        if !planReady { lines.append("The case and the options are still being prepared.") }
        if !caseSetup.isEmpty { lines.append("The case: \(caseSetup)") }
        for option in options {
            lines.append("Option \(option.id), \(option.title): \(option.onCase) Gives up: \(option.givesUp)"
                         + " Undo: \(option.undo).")
        }
        if !criteria.isEmpty {
            lines.append("Criteria, ranked" + (criteriaConfirmed ? " (the person confirmed them): " : " (waiting for the person to confirm): ")
                         + ranked.map(\.name).joined(separator: "; ") + ".")
        }
        if criteriaConfirmed, let option = option(recommended) {
            lines.append("Recommended: \(option.id), \(option.title). Why: \(recommendedWhy) It gives up: \(givesUp)")
        }
        if let flip { lines.append("It changes if: \(flip.condition)") }
        if phase == .running { lines.append("The read-only experiments are running. Nothing is needed from the person yet.") }
        if !experiments.isEmpty, experimentsSettled {
            lines.append("Experiment results:\n" + experiments.map {
                "- \($0.option): \($0.status == .failed ? "did not finish" : $0.summary)"
            }.joined(separator: "\n"))
        }
        if let picked, let option = option(picked) {
            lines.append("The person picked \(option.id), \(option.title)" + (pickedBy == "recommended" ? " (your recommendation)." : ".")
                         + (loggedPath.map { " Logged in \($0)." } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    public var nextTask: String {
        switch phase {
        case .criteria:
            guard planReady else { return "Say that you are preparing the case and the options." }
            if planFailed { return "Say that the options could not be prepared, and ask the person to name them." }
            return "Start with the case and its numbers, then say how each option does on it, one short sentence each,"
                + " by letter. Then name the top criteria in rank order and ask the person to confirm or change them."
                + " Give no recommendation yet."
        case .compare:
            var task = "Give the one recommendation and its reason in one sentence"
            if let option = option(recommended) { task += " (\(option.id), \(option.title): \(recommendedWhy))" }
            task += ". Say what it gives up (\(givesUp))"
            if let flip { task += " and what would change it (\(flip.condition))" }
            task += ". Then say that the person picks, by voice or with the Pick buttons."
            if runnable { task += " Offer to run each option as a read-only experiment first; run nothing before a yes." }
            return task
        case .running:
            return "Say that each option runs as its own read-only experiment, and that the results land together."
        case .results:
            return "Say in one sentence what the results changed, then ask which option the person picks."
        case .picked:
            return "Confirm the pick in a few words and say that it is in the decision log. Ask whether to hand it to"
                + " an agent run."
        case .handedOff:
            return ""
        }
    }
}

extension DecisionSession: SavedBoardSession {
    public static let pack = "decision"

    /// A running experiment is not idle.
    public func idles(at now: Date) -> Bool {
        isLive && phase != .running && now.timeIntervalSince(lastActivity) >= Self.idleLimit
    }
}

public final class DecisionStore: BoardSessionStore<DecisionSession>, @unchecked Sendable {
    public static let shared = DecisionStore()

    public func session(workflow workflowID: UUID) -> DecisionSession? {
        first { $0.workflowID == workflowID }
    }

    @discardableResult
    public func open(board: UUID, request: String, by: DecisionSession.OpenedBy, forkOf: UUID? = nil,
                     contractJSON: String? = nil) -> DecisionSession {
        var session = DecisionSession(board: board, request: request, openedBy: by, forkOf: forkOf)
        if let contractJSON { session.applyContract(contractJSON) }
        put(session, board: board)
        return session
    }
}

extension PresentationSkill {
    /// Opens only through its loop, like the brainstorm.
    public var presentsDecision: Bool { subjects.contains(Self.decisionSubject) }
}

extension Decide {
    /// Decided by a turn, applied by the app when the turn is staged.
    public enum DecisionStep: Sendable, Equatable, Codable {
        case open(request: String, by: DecisionSession.OpenedBy)
        case confirmCriteria
        case changeCriteria(String)
        case runOptions
        /// `by`: `person` or `recommended`.
        case pick(option: String, by: String, words: String)
        case whatIf(String)
        /// `evidence` or `for-customer`.
        case layer(String)
        case handOff
        case cancel
        case offTopic
        case resume

        public var traceName: String {
            switch self {
            case let .open(_, by): "open(\(by.rawValue))"
            case .confirmCriteria: "confirm-criteria"
            case .changeCriteria: "change-criteria"
            case .runOptions: "run-options"
            case let .pick(option, by, _): "pick(\(option),\(by))"
            case .whatIf: "what-if"
            case let .layer(id): "layer(\(id))"
            case .handOff: "hand-off"
            case .cancel: "cancel"
            case .offTopic: "off-topic"
            case .resume: "resume"
            }
        }
    }
}
