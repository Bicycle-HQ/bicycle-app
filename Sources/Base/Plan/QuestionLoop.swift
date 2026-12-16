import Foundation

// The question loop the brainstorm and the agent run share: one question at a time with a
// recommendation; voice, card clicks and typed text all go through `record`.

public enum QuestionLoop {
    /// How a question shows its options: text, small diagrams (`figure`) or mockups (`html`).
    public enum Show: String, Sendable, Equatable, Codable {
        case text, diagram, mockup
    }

    /// Only typed text turns on self-fill; a click is an answer like a spoken one.
    public enum Channel: String, Sendable, Equatable, Codable {
        case voice, form, typed
    }

    public static func fold(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Asked first on a board with no project folder; the folder picked is the answer.
    public static let projectFolderID = "project-folder"
    public static let chooseFolderOption = "Choose the project folder"

    public static func projectFolderQuestion() -> LoopQuestion {
        var question = LoopQuestion(id: projectFolderID, ask: "Which project folder should I build this in?",
                                    recommended: chooseFolderOption,
                                    why: "This board has no project folder yet, so nothing can be read or built.")
        question.asksBeforeStart = true
        return question
    }

    /// Asked before the builder check when the folder holds only hidden files.
    public static let newAppID = "new-app"

    public static func newAppQuestion(folder: String) -> LoopQuestion {
        let name = (folder as NSString).lastPathComponent
        var question = LoopQuestion(id: newAppID, ask: "The folder \(name) is empty. Should I build a new app there?",
                                    recommended: "Yes, build a new app in this folder",
                                    why: "There is no code in the folder yet, so a builder has nothing to read or change.",
                                    options: [LoopOption("Yes, build a new app in this folder"),
                                              LoopOption("No, wait until the app's code is in this folder")])
        question.asksBeforeStart = true
        return question
    }

    /// Only hidden files (dot names). A folder that cannot be read is not empty.
    public static func folderIsEmpty(_ path: String) -> Bool {
        guard !path.isEmpty, let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return names.allSatisfy { $0.hasPrefix(".") }
    }

    /// Asked on top of a pack's question limit: needed before anything can be checked or built.
    public static func asksOnTopOfLimit(_ question: LoopQuestion) -> Bool {
        question.id == projectFolderID || question.id == newAppID || question.fromBuilderCheck
    }

    public static let ideaWordCap = 12

    /// A parked idea is short, never the whole transcript: the clause after the last "can you"
    /// (and the like), else the first non-bare sentence, cut to `ideaWordCap` words.
    public static func shortIdea(_ words: String) -> String {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        let markers = ["can you ", "could you ", "would you ", "what about ", "how about ", "why not "]
        var clause = text
        if let found = markers.compactMap({ lower.range(of: $0, options: .backwards) })
            .max(by: { $0.lowerBound < $1.lowerBound }) {
            let offset = lower.distance(from: lower.startIndex, to: found.upperBound)
            if let start = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex) {
                clause = String(text[start...])
            }
        } else {
            let sentences = text.split(whereSeparator: { ".?!".contains($0) })
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let bare: Set<String> = ["no", "yes", "ok", "okay", "yeah", "sure", "so", "and", "well", "hmm"]
            clause = sentences.first { !bare.contains(leadingWords($0, 3)) } ?? sentences.first ?? text
        }
        if let end = clause.firstIndex(where: { ".?!".contains($0) }) { clause = String(clause[..<end]) }
        let kept = clause.split(whereSeparator: { $0.isWhitespace })
        var idea = kept.prefix(ideaWordCap).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-"))
        if kept.count > ideaWordCap { idea += "…" }
        guard let first = idea.first else { return "" }
        return first.uppercased() + idea.dropFirst()
    }

    /// Two ideas with the same leading words are the same idea.
    public static func leadingWords(_ text: String, _ count: Int = 4) -> String {
        String(text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " })
            .split(separator: " ").prefix(count).joined(separator: " ")
    }

    /// What the picture is asked to draw when the person asks to see something in a loop.
    /// `place` is the show move's place: the card asks for the screen itself; only the whiteboard
    /// asks for a flow of steps.
    public static func showRequest(words: String, intent: String, decisions: [String],
                                   current: LoopQuestion?, place: LoopVoice.ShowPlace = .whiteboard) -> String {
        let asked = words.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = [place == .card
                     ? "Draw the screen itself, as the person will see it with the change applied: the dialog,"
                        + " window or view, with its fields, buttons and labels. It is one screen, not a flow of"
                        + " steps. The person asked to see: \"\(asked)\""
                     : "Draw, as a flow of boxes and arrows in the order a user goes through them, what the person"
                        + " asked to see: \"\(asked)\"",
                     "It is about what is being designed: \(intent)"]
        if !decisions.isEmpty {
            lines.append("Use what is decided so far:\n" + decisions.map { "- " + $0 }.joined(separator: "\n"))
        }
        if let current {
            lines.append("Still open, the question being asked: \(current.ask) Recommended: \(current.recommended)."
                         + (place == .card ? " Show the recommended answer on the screen."
                                           : " Mark the step it decides."))
        }
        return lines.joined(separator: "\n")
    }

    /// A recited list of steps, drawn as a flow (no list is cut on a loop turn).
    public static func flowRequest(_ items: [String]) -> String {
        "Draw these steps as a flow, one box per step, arrows in this order:\n"
            + items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }
}

/// `id` nil answers the question asked last.
public struct LoopAnswer: Sendable, Equatable, Codable {
    public var id: String?
    public var words: String
    public var recommended: Bool
    public var channel: QuestionLoop.Channel

    public init(id: String?, words: String, recommended: Bool, channel: QuestionLoop.Channel = .voice) {
        self.id = id
        self.words = words
        self.recommended = recommended
        self.channel = channel
    }
}

/// `show: diagram`: one option drawn as a small island `Flow`. Also draws a design's shape
/// (user flow, data flow, states, or a schema as a table) and the agent run's plan.
public struct LoopFigure: Sendable, Equatable, Codable {
    public struct Node: Sendable, Equatable, Codable {
        public var id: String
        public var label: String
        public var detail: String
        /// `neutral`, `accent`, `warning`, `good`, or empty.
        public var tone: String
        /// `box`, `decision`, `start`, `end`, `store`, or empty (a box).
        public var shape: String = ""
        /// `added`, `removed`, `changed`, `same`, or empty (no mark).
        public var change: String = ""
    }

    public struct Edge: Sendable, Equatable, Codable {
        public var from: String
        public var to: String
        public var carries: String
        /// `added`, `removed`, `changed`, `same`, or empty (no mark).
        public var change: String = ""
    }

    public var nodes: [Node]
    public var edges: [Edge]
    /// `user_flow`, `data_flow`, `states`, `schema`, or empty (a flow).
    public var kind: String = ""
    /// Drawn as the figure's frame. Empty: no frame.
    public var title: String = ""
    /// `schema` only: no nodes.
    public var columns: [String] = []
    public var rows: [[String]] = []

    public static let shapes = ["box", "decision", "start", "end", "store"]
    public static let changes = ["added", "removed", "changed", "same"]
    public static let kinds = ["user_flow", "data_flow", "states", "schema"]
    static let tones = ["neutral", "accent", "warning", "good"]

    public var isTable: Bool { kind == "schema" }

    /// `nil` when any part is bad: no node, more than `maxNodes`, a node with no id or label, a
    /// repeated id, or an edge that names an unknown node or carries nothing. A schema needs 2-6
    /// columns and 1-12 rows; a short row is padded, a long one cut.
    public static func parse(_ value: Any?, maxNodes: Int = 8) -> LoopFigure? {
        guard let object = value as? [String: Any] else { return nil }
        func text(_ any: Any?) -> String { ((any as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let kind = kinds.contains(text(object["kind"])) ? text(object["kind"]) : ""
        let title = text(object["title"])
        if kind == "schema" {
            let columns = ((object["columns"] as? [Any]) ?? []).map(text).filter { !$0.isEmpty }
            guard (2...6).contains(columns.count) else { return nil }
            let rows: [[String]] = ((object["rows"] as? [Any]) ?? []).compactMap { raw in
                guard let cells = raw as? [Any] else { return nil }
                let row = cells.map { cell in (cell as? NSNumber).map(\.stringValue) ?? text(cell) }
                guard row.contains(where: { !$0.isEmpty }) else { return nil }
                return Array((row + Array(repeating: "", count: columns.count)).prefix(columns.count))
            }
            guard (1...12).contains(rows.count) else { return nil }
            return LoopFigure(nodes: [], edges: [], kind: kind, title: title, columns: columns, rows: rows)
        }
        guard let rawNodes = object["nodes"] as? [Any] else { return nil }
        var nodes: [Node] = []
        for raw in rawNodes {
            guard let item = raw as? [String: Any] else { return nil }
            let id = text(item["id"])
            let label = text(item["label"])
            guard !id.isEmpty, !label.isEmpty, !nodes.contains(where: { $0.id == id }) else { return nil }
            let tone = text(item["tone"])
            let shape = text(item["shape"])
            nodes.append(Node(id: id, label: label, detail: text(item["detail"]),
                              tone: tones.contains(tone) ? tone : "",
                              shape: shapes.contains(shape) && shape != "box" ? shape : ""))
        }
        guard (1...maxNodes).contains(nodes.count) else { return nil }
        let ids = Set(nodes.map(\.id))
        var edges: [Edge] = []
        for raw in (object["edges"] as? [Any]) ?? [] {
            guard let item = raw as? [String: Any] else { return nil }
            let edge = Edge(from: text(item["from"]), to: text(item["to"]), carries: text(item["carries"]))
            guard ids.contains(edge.from), ids.contains(edge.to), !edge.carries.isEmpty else { return nil }
            edges.append(edge)
        }
        return LoopFigure(nodes: nodes, edges: edges, kind: kind, title: title)
    }

    /// Writes the figure as OpenUI statements through `add(id, expression)` and returns its own
    /// statement's ref. A `FlowEdge` has no label: a branch answer is its `carries`.
    @discardableResult
    public func write(_ ref: String, framed: Bool = false, add: (String, String) -> Void) -> String {
        func s(_ text: String) -> String { OpenUILang.string(text) }
        if isTable {
            var cols: [String] = []
            for (c, column) in columns.enumerated() {
                let id = "\(ref)_c\(c + 1)"
                add(id, "Col(\(s(column)), [\(rows.map { s($0[c]) }.joined(separator: ", "))])")
                cols.append(id)
            }
            add(ref, "Table(\(OpenUILang.list(cols)))")
            return ref
        }
        var nodeIDs: [String] = []
        for (j, node) in nodes.enumerated() {
            let id = "\(ref)_n\(j + 1)"
            var args = [s(node.id), s(node.label)]
            let tail = [node.detail, node.tone, node.shape, node.change]
            if let last = tail.lastIndex(where: { !$0.isEmpty }) {
                for (k, value) in tail.prefix(last + 1).enumerated() {
                    // The island's FlowNode contract: empty tone/shape is null, empty detail is "".
                    args.append(value.isEmpty && k > 0 ? "null" : s(value))
                }
            }
            add(id, "FlowNode(\(args.joined(separator: ", ")))")
            nodeIDs.append(id)
        }
        var edgeIDs: [String] = []
        for (j, edge) in edges.enumerated() {
            let id = "\(ref)_e\(j + 1)"
            add(id, "FlowEdge(\(s(edge.from)), \(s(edge.to)), \(s(edge.carries))"
                + (edge.change.isEmpty ? "" : ", \(s(edge.change))") + ")")
            edgeIDs.append(id)
        }
        add(ref, "Flow(\(OpenUILang.list(nodeIDs)), \(OpenUILang.list(edgeIDs))"
            + (framed && !title.isEmpty ? ", \(s(title))" : "") + ")")
        return ref
    }

    /// For a document that draws no figure: a table for a schema, else one line per arrow.
    public var markdown: String {
        func cell(_ text: String) -> String {
            text.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
        }
        var lines: [String] = []
        if isTable {
            lines.append("| " + columns.map(cell).joined(separator: " | ") + " |")
            lines.append("|" + columns.map { _ in " --- |" }.joined())
            lines += rows.map { "| " + $0.map(cell).joined(separator: " | ") + " |" }
        } else {
            func name(_ id: String) -> String { nodes.first { $0.id == id }?.label ?? id }
            lines += edges.map { "- \(name($0.from)) → \(name($0.to)): \($0.carries)" }
            let named = Set(edges.flatMap { [$0.from, $0.to] })
            lines += nodes.filter { !named.contains($0.id) }.map { "- " + $0.label + ($0.detail.isEmpty ? "" : ": " + $0.detail) }
        }
        // A document block holds no blank line.
        let body = lines.joined(separator: "\n")
        return title.isEmpty ? body : title + "\n\n" + body
    }
}

public struct LoopOption: Sendable, Equatable, Codable {
    public var key: String
    public var title: String
    public var detail: String
    public var figure: LoopFigure?
    /// `show: mockup`: inline styles, no scripts; drawn in a sandboxed frame.
    public var html: String?

    /// A longer mockup is dropped and the question shows as text.
    public static let htmlCap = 6000

    public init(key: String, title: String, detail: String = "", figure: LoopFigure? = nil, html: String? = nil) {
        self.key = key
        self.title = title
        self.detail = detail
        self.figure = figure
        self.html = html
    }

    public init(_ title: String) {
        self.init(key: title, title: title)
    }

    /// `nil` when empty, too long, or with a script.
    public static func mockup(_ value: Any?) -> String? {
        let html = ((value as? String) ?? "").replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !html.isEmpty, html.count <= htmlCap, html.range(of: "<script", options: .caseInsensitive) == nil
        else { return nil }
        return html
    }

    /// Plain strings or objects with a `title` (`key` defaults to the title). A bad figure or
    /// mockup is dropped; the option stays.
    public static func parse(_ value: Any?) -> [LoopOption] {
        ((value as? [Any]) ?? []).compactMap { item -> LoopOption? in
            if let text = item as? String {
                let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return title.isEmpty ? nil : LoopOption(title)
            }
            guard let item = item as? [String: Any] else { return nil }
            let title = ((item["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = ((item["key"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return LoopOption(key: key.isEmpty ? title : key, title: title, detail: (item["detail"] as? String) ?? "",
                              figure: LoopFigure.parse(item["figure"]), html: mockup(item["html"]))
        }
    }
}

/// One open decision, with the answer Bicycle recommends.
public struct LoopQuestion: Sendable, Equatable, Codable {
    public var id: String
    public var ask: String
    public var recommended: String
    public var why: String
    public var options: [LoopOption]
    public var dependsOn: [String]
    /// `person`: only the person can decide it. `agent`: a fact Bicycle finds; never asked.
    public var owner: String
    /// Only these are asked, unless the person asked to stress-test.
    public var changesBuild: Bool
    public var answer: String?
    public var answeredBy: String?
    /// `nil` for Bicycle's picks and found facts.
    public var answeredVia: QuestionLoop.Channel?
    /// The spoken words the loop took as this answer, so a brief does not repeat them as talk.
    public var heard: String?
    /// Listed and never asked.
    public var parked = false
    public var askedAt: Date?
    public var costIfWrong = ""
    /// Raised by the builder check, not by the plan call.
    public var fromBuilderCheck = false
    public var show: QuestionLoop.Show = .text
    /// The work cannot start without the person's answer. Never picked; a send asks it first. Optional so saved runs decode.
    public var asksBeforeStart: Bool?
    /// The person's later words that change the card's answer; the question is open again until they pick one.
    public var later: LoopLater?

    public init(id: String, ask: String, recommended: String, why: String = "", options: [LoopOption] = [],
                dependsOn: [String] = [], owner: String = "person", changesBuild: Bool = true) {
        self.id = id
        self.ask = ask
        self.recommended = recommended
        self.why = why
        self.options = options
        self.dependsOn = dependsOn
        self.owner = owner
        self.changesBuild = changesBuild
    }

    public var isOpen: Bool { answer == nil && !parked }
    public var beforeStart: Bool { asksBeforeStart == true || later != nil || id == QuestionLoop.projectFolderID }
    /// What a yes takes: the later words while they wait for a pick, else the recommendation.
    public var suggested: String { later?.words ?? recommended }
    public var isPersons: Bool { owner != "agent" }

    public var howSettled: String {
        if parked { return "parked: the person cannot answer it now" }
        guard answer != nil else { return "open" }
        switch answeredBy {
        case "picked": return "Bicycle's pick: the person left it open"
        case "found": return "found in the project by a read-only look"
        case "recommended":
            switch answeredVia {
            case .form: return "the person clicked the recommended option on the card"
            case .typed: return "the person typed the recommended answer on the card"
            default: return "the person said yes to the recommended answer" + (heard.map { ", in the words \"\($0)\"" } ?? "")
            }
        default:
            switch answeredVia {
            case .form: return "the person clicked another option on the card"
            case .typed: return "the person typed their own text on the card"
            default: return "the person said it in their own words"
            }
        }
    }

    /// The recommendation first, even when the plan did not list it.
    public var cardOptions: [LoopOption] {
        let recommended = recommended.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        var result: [LoopOption] = []
        let listed = options.first { QuestionLoop.fold($0.title) == QuestionLoop.fold(recommended) }
        for option in [listed ?? LoopOption(recommended)] + options {
            let title = option.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, seen.insert(QuestionLoop.fold(title)).inserted else { continue }
            var kept = option
            kept.title = title
            result.append(kept)
        }
        return result
    }

    /// `nil` when the question shows as text or any option lacks its figure (the card falls back
    /// to buttons).
    public var visualOptions: [LoopOption]? {
        let all = cardOptions
        guard show != .text, (2...4).contains(all.count) else { return nil }
        let complete = all.allSatisfy { show == .diagram ? $0.figure != nil : $0.html != nil }
        return complete ? all : nil
    }

    /// `diagram` and `mockup` stay only when every option has its figure or html.
    public mutating func setShow(_ value: Any?) {
        show = QuestionLoop.Show(rawValue: ((value as? String) ?? "").lowercased()) ?? .text
        if visualOptions == nil { show = .text }
    }
}

/// Words said after a card answer that change it, beside the answer they would replace.
public struct LoopLater: Sendable, Equatable, Codable {
    public var words: String
    public var cardAnswer: String

    public init(words: String, cardAnswer: String) {
        self.words = words
        self.cardAnswer = cardAnswer
    }
}

/// A decision: an answered question, or a choice stated by Bicycle or added
/// by the person in their own words.
public struct LoopDecision: Sendable, Equatable, Codable {
    public var questionID: String
    public var what: String
    public var why: String
    /// `person`, `recommended` (yes to the recommendation), `picked` (Bicycle took its
    /// recommendation for an open question) or `stated`.
    public var by: String
    /// `design`, `builder-check`, or empty (read from `by`).
    public var source: String
    public var costIfWrong: String

    public init(questionID: String = "", what: String, why: String = "", by: String,
                source: String = "", costIfWrong: String = "") {
        self.questionID = questionID
        self.what = what
        self.why = why
        self.by = by
        self.source = source
        self.costIfWrong = costIfWrong
    }

    public var owner: String { isMine ? "bicycle" : "person" }

    public var isMine: Bool { by == "stated" || by == "picked" }

    public var sourceWords: String {
        switch source {
        case "design": return "the design doc"
        case "builder-check": return "Bicycle's stated call, from the builder check"
        default:
            switch by {
            case "recommended": return "the person's answer (took the recommendation)"
            case "person": return "the person's answer"
            default: return "Bicycle's stated call"
            }
        }
    }
}

/// A skill pack that runs the question loop; the pack keeps its own phases.
public protocol LoopPack {
    var questions: [LoopQuestion] { get set }
    var stated: [LoopDecision] { get set }
    /// The question a bare "yes" answers.
    var askedID: String? { get set }
    var stressTest: Bool { get set }
    /// The voice stops asking and the loop waits for "Go with these".
    var selfFill: Bool { get set }
    /// Unsent typed text by question id; Go takes it as that field's answer.
    var drafts: [String: String] { get set }
    /// The loop asks nothing and does not move on until the person speaks or clicks again.
    var waiting: Bool { get set }
    /// Send was asked before the loop could send; it goes once it can. A cancelled chooser sends nothing.
    var sendPending: Bool { get set }
    var planReady: Bool { get }
    var planFailed: Bool { get }
    var askable: [LoopQuestion] { get }
    var nextQuestion: LoopQuestion? { get }
    /// The card shows its form with Go; typing in a field turns on self-fill.
    var isAsking: Bool { get }
    // Hard cap on answered questions, whatever Jev says; a stress test lifts it.
    var questionCap: Int { get set }
    // From this many answers on, Jev's `enough_to_start` is asked after each.
    var enoughAfter: Int { get set }
    /// Idempotent.
    mutating func advance()
}

extension LoopPack {
    /// Person-answered questions only: not Bicycle's picks, found facts, or questions asked on top
    /// of the limit. The cap and `enough_to_start` read this count.
    public var answeredCount: Int {
        questions.filter {
            $0.isPersons && $0.answer != nil && $0.answeredBy != "picked" && !QuestionLoop.asksOnTopOfLimit($0)
        }.count
    }

    public var capReached: Bool { !stressTest && answeredCount >= questionCap }

    // Ask `enough_to_start` only where it can change the outcome.
    /// Self-fill and a waiting loop do not stop it: every card click turns self-fill on, and an
    /// answer ends the wait.
    public var asksEnough: Bool {
        planReady && isAsking && !stressTest && nextQuestion != nil
            && answeredCount >= enoughAfter - 1 && answeredCount < questionCap
    }

    /// A question the work cannot start without comes first, whatever the cap.
    public var nextQuestion: LoopQuestion? { askFirst ?? (capReached ? nil : openQuestions.first) }

    /// The one question a send asks the person before anything goes.
    public var askFirst: LoopQuestion? { openQuestions.first(where: \.beforeStart) }

    public func question(_ id: String) -> LoopQuestion? { questions.first { $0.id == id } }

    public var openQuestions: [LoopQuestion] { askable.filter(\.isOpen) }

    public var parked: [LoopQuestion] { questions.filter(\.parked) }

    /// In card order: answered questions, then stated choices.
    public var decisions: [LoopDecision] {
        questions.compactMap { question in
            guard question.isPersons, let answer = question.answer else { return nil }
            return LoopDecision(questionID: question.id, what: question.ask + " " + answer,
                                why: question.answeredBy == "recommended" || question.answeredBy == "picked" ? question.why : "",
                                by: question.answeredBy ?? "person", costIfWrong: question.costIfWrong)
        } + stated
    }

    /// No id answers the question asked last. A named question no longer open is not answered again.
    public mutating func answer(_ id: String?, words: String, recommended: Bool) {
        guard let index = questions.firstIndex(where: { $0.id == (id ?? askedID) && $0.isOpen }) else { return }
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        questions[index].answer = recommended || trimmed.isEmpty ? questions[index].suggested : trimmed
        questions[index].answeredBy = recommended || trimmed.isEmpty ? "recommended" : "person"
        questions[index].later = nil
    }

    /// Later words that change an answered question: its answer is set aside and the question is asked again,
    /// the later words against the card answer, before anything is sent.
    public mutating func heardLater(_ id: String, words: String) {
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = questions.firstIndex(where: { $0.id == id && !$0.parked }),
              let card = questions[index].later?.cardAnswer ?? questions[index].answer else { return }
        questions[index].later = LoopLater(words: trimmed, cardAnswer: card)
        questions[index].answer = nil
        questions[index].answeredBy = nil
        questions[index].answeredVia = nil
        questions[index].heard = nil
        askedID = id
    }

    /// The one answer path for voice, click and typed answers. A card answer names its question, so
    /// it may change a filled field. Only a typed answer turns on self-fill.
    public mutating func record(_ id: String?, words: String, recommended: Bool, via channel: QuestionLoop.Channel) {
        waiting = false
        recordAnswer(id, words: words, recommended: recommended, via: channel)
    }

    /// The person said to stop or wait: any answer is recorded, then nothing moves on and the voice asks nothing.
    public mutating func hold(_ answer: LoopAnswer?) {
        waiting = true
        if let answer {
            recordAnswer(answer.id, words: answer.words, recommended: answer.recommended, via: answer.channel)
        }
    }

    public mutating func endWait() {
        guard waiting else { return }
        waiting = false
        advance()
    }

    private mutating func recordAnswer(_ id: String?, words: String, recommended: Bool, via channel: QuestionLoop.Channel) {
        // A click, like typed text, means the person fills the card: nothing is spoken until they speak or press Go.
        if channel != .voice { selfFill = true }
        do {
            if let id, let index = questions.firstIndex(where: { $0.id == id && !$0.parked && $0.answer != nil }) {
                questions[index].answer = nil
                questions[index].answeredBy = nil
            }
        }
        let target = id ?? askedID
        let opened = target.flatMap { question($0)?.isOpen } == true
        answer(id, words: words, recommended: recommended)
        if opened, let target, let index = questions.firstIndex(where: { $0.id == target }), questions[index].answer != nil {
            questions[index].answeredVia = channel
            questions[index].heard = channel == .voice ? words.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
        if let target, question(target)?.answer != nil { drafts[target] = nil }
        advance()
    }

    /// The person's words the form took: a card press, or a spoken answer. Briefs take these from the form, not as talk.
    public func formTook(_ words: String) -> Bool {
        LoopClick(words) != nil || questions.contains { question in
            question.heard.map { $0 == words || $0.hasSuffix(" " + words) } ?? false
        }
    }

    /// Keeps unsent text as a draft (empty drops it); typing while asking turns on self-fill.
    public mutating func keepDraft(_ id: String, text: String) {
        guard askable.contains(where: { $0.id == id }) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        drafts[id] = trimmed.isEmpty ? nil : trimmed
        if !trimmed.isEmpty, planReady, isAsking { selfFill = true }
    }

    /// On Go, typed drafts become answers; empty fields stay open for `takeRecommendations`.
    public mutating func takeDrafts() {
        for question in openQuestions {
            guard let text = drafts[question.id], !text.isEmpty else { continue }
            record(question.id, words: text,
                   recommended: QuestionLoop.fold(text) == QuestionLoop.fold(question.recommended), via: .typed)
        }
    }

    /// No id: the one asked last.
    public mutating func park(_ id: String?) {
        guard let index = questions.firstIndex(where: { $0.id == (id ?? askedID) && $0.isOpen }) else { return }
        questions[index].parked = true
    }

    /// A side idea raised instead of an answer: parked, listed, never asked. An idea with the same
    /// leading words as a parked one is kept once.
    public mutating func parkIdea(_ words: String) {
        let idea = QuestionLoop.shortIdea(words)
        let lead = QuestionLoop.leadingWords(idea)
        guard !idea.isEmpty, !lead.isEmpty,
              !questions.contains(where: { $0.parked && QuestionLoop.leadingWords($0.ask) == lead })
        else { return }
        var item = LoopQuestion(id: "idea\(questions.count + 1)", ask: idea, recommended: "", changesBuild: false)
        item.parked = true
        questions.append(item)
    }

    public mutating func askProjectFolderFirst() {
        guard question(QuestionLoop.projectFolderID) == nil else { return }
        questions.insert(QuestionLoop.projectFolderQuestion(), at: 0)
    }

    public func pickedProjectFolder(since before: Self?) -> Bool {
        before?.question(QuestionLoop.projectFolderID)?.isOpen == true
            && question(QuestionLoop.projectFolderID)?.answer != nil
    }

    /// No folder: the question is open again and asked next.
    public mutating func settleProjectFolder(_ folder: String?) {
        guard let index = questions.firstIndex(where: { $0.id == QuestionLoop.projectFolderID }) else { return }
        questions[index].answer = folder
        questions[index].answeredBy = folder == nil ? nil : "person"
        advance()
    }

    /// Open questions take their recommendation as Bicycle's pick. A question asked before start is never picked.
    public mutating func takeRecommendations() {
        for question in openQuestions where !question.beforeStart {
            guard let index = questions.firstIndex(where: { $0.id == question.id }) else { continue }
            questions[index].answer = questions[index].recommended
            questions[index].answeredBy = "picked"
        }
    }

    public var needsProjectFolder: Bool { question(QuestionLoop.projectFolderID)?.isOpen == true }

    /// Every open field with nothing typed, except those asked before start.
    public var openForSend: [LoopQuestion] {
        var after = self
        after.takeDrafts()
        return after.openQuestions.filter { !$0.beforeStart }
    }

    /// Typed fields take their text, other open questions Bicycle's pick, and the loop stops asking.
    public mutating func takeAllForSend() {
        takeDrafts()
        takeRecommendations()
        selfFill = false
        waiting = false
        sendPending = false
    }
}
