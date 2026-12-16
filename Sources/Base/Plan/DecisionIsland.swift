import Foundation

// Written by Bicycle from the session, not by a model. Buttons send fixed words read with no Jev call.

public enum DecisionIsland {

    public enum Click: Sendable, Equatable {
        case confirmCriteria
        case pick(option: String)
        case runOptions
        case whatIf
        case layer(String)
        case handOff
    }

    public static let confirmWords = "Use these criteria."
    public static let runWords = "Run the options."
    public static let flipWords = "Show where it flips."
    public static let handOffWords = "Hand the pick to an agent run."
    public static let layerWords = ["evidence": "Show the evidence for each criterion.",
                                    "for-customer": "Write a version for the customer."]

    public static func pickWords(_ option: DecisionSession.Option) -> String { "Pick option \(option.id): \(option.title)" }

    public static func click(_ text: String) -> Click? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch words {
        case confirmWords: return .confirmCriteria
        case runWords: return .runOptions
        case flipWords: return .whatIf
        case handOffWords: return .handOff
        default: break
        }
        if let layer = layerWords.first(where: { $0.value == words })?.key { return .layer(layer) }
        let prefix = "Pick option "
        guard words.hasPrefix(prefix), let colon = words.firstIndex(of: ":") else { return nil }
        let id = words[words.index(words.startIndex, offsetBy: prefix.count)..<colon].trimmingCharacters(in: .whitespaces)
        return id.isEmpty ? nil : .pick(option: id)
    }

    public static func title(_ session: DecisionSession) -> String { "Decide: " + session.topic }

    static func subtitle(_ session: DecisionSession) -> String {
        let label = session.phaseLabels[session.phase.rawValue] ?? session.phase.rawValue.capitalized
        return session.paused ? "Paused · " + label : label
    }

    /// Each only when it has material, then the layers the person asked for.
    public static func sections(_ session: DecisionSession) -> [String] {
        let fallback: [String] = switch session.phase {
        case .criteria: ["case", "criteria", "questions"]
        case .compare: ["case", "compare", "recommendation", "options", "questions"]
        case .running: ["compare", "run", "options"]
        case .results: ["compare", "run", "recommendation", "options"]
        case .picked: ["recommendation", "status"]
        case .handedOff: ["status"]
        }
        var anchors = (session.phaseSections[session.phase.rawValue] ?? fallback)
        if !session.planReady { anchors = ["case"] }
        anchors += session.layersShown
        return anchors.filter { anchor in
            switch anchor {
            case "case", "status": true
            case "criteria": !session.criteria.isEmpty
            case "compare", "options": !session.options.isEmpty
            case "recommendation": !session.recommended.isEmpty || session.picked != nil
            case "run": !session.experiments.isEmpty
            case "questions": !session.questions.isEmpty
            case "evidence": !session.criteria.isEmpty
            case "for-customer": true
            default: false
            }
        }
    }

    // MARK: The comparison chart

    static let chartCap = 2

    /// A ranked criterion every option meets with a real number in one unit.
    struct NumericRow: Equatable {
        var criterion: DecisionSession.Criterion
        var options: [String]
        var values: [Double]
        var unit: String
    }

    /// "180 ms" → 180 "ms"; "5k writes/s" → 5000; "2M" → 2,000,000 (lower-case "m" is a unit).
    /// `nil` for words, or a number with more than a short unit.
    static func number(_ text: String) -> (value: Double, unit: String)? {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var currency = ""
        if let first = rest.first, "$€£₹¥".contains(first) {
            currency = String(first)
            rest = rest.dropFirst()
        }
        let digits = rest.prefix { $0.isNumber || $0 == "." || $0 == "," || $0 == "-" }
        guard let value = Double(digits.replacingOccurrences(of: ",", with: "")) else { return nil }
        rest = rest.dropFirst(digits.count)
        var scale = 1.0
        if let first = rest.first, "kKM".contains(first), rest.dropFirst().first.map({ !$0.isLetter }) ?? true {
            scale = "kK".contains(first) ? 1_000 : 1_000_000
            rest = rest.dropFirst()
        }
        let unit = currency + rest.trimmingCharacters(in: .whitespaces)
        guard unit.count <= 16, !unit.contains(" and "), !unit.contains(",") else { return nil }
        return (value * scale, unit)
    }

    /// Every option's value is a real number (measured, or with non-estimate evidence) in one unit.
    /// Code reads the numbers; no model writes the chart.
    static func numericCriteria(_ session: DecisionSession) -> [NumericRow] {
        guard session.options.count >= 2 else { return [] }
        return session.ranked.compactMap { criterion -> NumericRow? in
            var values: [Double] = []
            var units = Set<String>()
            for option in session.options {
                guard let cell = session.cell(option.id, criterion.id),
                      cell.measured || !(cell.evidence.isEmpty || cell.evidence.lowercased().contains("estimate")),
                      let read = number(cell.value) else { return nil }
                values.append(read.value)
                units.insert(read.unit.lowercased())
            }
            guard units.count == 1 else { return nil }
            let unit = session.cell(session.options[0].id, criterion.id).flatMap { number($0.value)?.unit } ?? ""
            return NumericRow(criterion: criterion, options: session.options.map(\.id), values: values, unit: unit)
        }
    }

    /// `Chart` takes numeric axes only, so each option is its table place (1, 2, 3) on x, named by the x label.
    static func chartExpression(title: String, labels: [String], values: [Double], unit: String) -> String {
        func number(_ value: Double) -> String {
            value.rounded() == value && abs(value) < 1e15 ? String(Int(value)) : String(value)
        }
        let points = values.enumerated().map { "[\($0.offset + 1), \(number($0.element))]" }
        let key = labels.enumerated().map { "\($0.offset + 1) = \($0.element)" }.joined(separator: ", ")
        let x = "{label: \(OpenUILang.string("Option (" + key + ")")), min: 0, max: \(labels.count + 1)}"
        let y = unit.isEmpty
            ? "{label: \(OpenUILang.string(title))}"
            : "{label: \(OpenUILang.string(title)), unit: \(OpenUILang.string(unit))}"
        return "Chart(\(OpenUILang.string("bar")), \(x), \(y), "
            + "[ChartSeries(\(OpenUILang.string(title)), [\(points.joined(separator: ", "))])], [], "
            + "\(OpenUILang.string(title)))"
    }

    static func strings(_ items: [String]) -> String {
        "[" + items.map(OpenUILang.string).joined(separator: ", ") + "]"
    }

    public static func text(_ session: DecisionSession, labels: [String: String] = [:]) -> String {
        var statements: [String] = []
        var root = ["header"]
        func s(_ text: String) -> String { OpenUILang.string(text) }
        func add(_ id: String, _ expr: String) { statements.append(OpenUILang.statement(id, expr)) }
        func heading(_ anchor: String, _ fallback: String) -> String {
            let id = "h_" + anchor.replacingOccurrences(of: "-", with: "_")
            add(id, "TextContent(\(s(labels[anchor] ?? fallback)), \(s("small-heavy")))")
            return id
        }
        func button(_ id: String, _ title: String, _ detail: String, _ label: String, _ words: String) {
            add(id, "ListItem(\(s(title)), \(s(detail)), null, \(s(label)), Action([@ToAssistant(\(s(words)))]))")
        }
        add("header", "CardHeader(\(s(title(session))), \(s(subtitle(session))))")
        for anchor in sections(session) {
            var children: [String] = []
            let key = anchor.replacingOccurrences(of: "-", with: "_")
            switch anchor {
            case "case":
                children = [heading(anchor, "The case")]
                if !session.planReady {
                    add("case_wait", "Prose(\(s(session.request)))")
                    add("case_note", "Callout(\(s("info")), \(s("Preparing")), \(s("Preparing the case and the options.")))")
                    children += ["case_wait", "case_note"]
                    break
                }
                add("case_text", "Prose(\(s(session.caseSetup.isEmpty ? session.question : session.caseSetup)))")
                children.append("case_text")
                var rows: [String] = []
                for (index, option) in session.options.enumerated() {
                    let id = "walk_\(index + 1)"
                    add(id, "TaggedItem(\(s(option.id)), \(s(option.title + ": " + option.onCase)), \(s("neutral")))")
                    rows.append(id)
                }
                if !rows.isEmpty {
                    add("walk_list", "ListBlock(\(OpenUILang.list(rows)))")
                    children.append("walk_list")
                }
                if session.paused {
                    add("case_paused", "Callout(\(s("info")), \(s("Paused")), \(s("Say \"back to the decision\" to go on.")))")
                    children.append("case_paused")
                }
            case "criteria":
                children = [heading(anchor, "What matters, ranked")]
                var rows: [String] = []
                for criterion in session.ranked {
                    let id = "cr_\(rows.count + 1)"
                    let source = criterion.sourceRef.isEmpty ? criterion.sourceKind : criterion.sourceKind + ": " + criterion.sourceRef
                    let detail = [criterion.name, criterion.why, "Source: " + source].filter { !$0.isEmpty }.joined(separator: " · ")
                    add(id, "TaggedItem(\(s("\(criterion.rank)")), \(s(detail)), \(s("neutral")))")
                    rows.append(id)
                }
                if !session.criteriaConfirmed {
                    button("cr_confirm", "Use these criteria", "Or say what to change.", "Confirm", confirmWords)
                    rows.append("cr_confirm")
                }
                add("cr_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("cr_list")
            case "compare":
                children = [heading(anchor, "Side by side")]
                let ranked = session.ranked
                var cols: [String] = []
                add("col_c", "Col(\(s("Criterion")), \(strings(ranked.map(\.name) + ["Gives up", "Undo"])))")
                cols.append("col_c")
                for (index, option) in session.options.enumerated() {
                    let id = "col_\(index + 1)"
                    let values = ranked.map { criterion -> String in
                        guard let cell = session.cell(option.id, criterion.id) else { return "-" }
                        return cell.value + (cell.measured ? " (measured)" : "")
                    } + [option.givesUp, option.undo + (option.undoWhy.isEmpty ? "" : ": " + option.undoWhy)]
                    add(id, "Col(\(s(option.id + ": " + option.title)), \(strings(values)))")
                    cols.append(id)
                }
                add("cmp_table", "Table(\(OpenUILang.list(cols)))")
                children.append("cmp_table")
                // A chart only for a ranked criterion with real numbers in one unit.
                for (index, row) in numericCriteria(session).prefix(chartCap).enumerated() {
                    let id = "cmp_chart_\(index + 1)"
                    add(id, chartExpression(title: row.criterion.name + (row.unit.isEmpty ? "" : " (\(row.unit))"),
                                            labels: row.options, values: row.values, unit: row.unit))
                    children.append(id)
                }
            case "recommendation":
                children = [heading(anchor, session.picked == nil ? "Recommendation" : "Picked")]
                if let picked = session.picked.flatMap(session.option) {
                    add("rec_pick", "TaggedItem(\(s("Picked")), \(s(picked.id + ": " + picked.title + (session.pickedBy == "recommended" ? " (the recommendation)" : ""))), \(s("good")))")
                    add("rec_gives", "TaggedItem(\(s("Gives up")), \(s(picked.givesUp)), \(s("neutral")))")
                    children += ["rec_pick", "rec_gives"]
                } else if let option = session.option(session.recommended) {
                    add("rec_opt", "TaggedItem(\(s("Recommended")), \(s(option.id + ": " + option.title + ". " + session.recommendedWhy)), \(s("accent")))")
                    add("rec_gives", "TaggedItem(\(s("Gives up")), \(s(session.givesUp)), \(s("neutral")))")
                    children += ["rec_opt", "rec_gives"]
                }
                if let flip = session.flip {
                    add("rec_flip", "TaggedItem(\(s("Changes if")), \(s(flip.condition)), \(s("neutral")))")
                    children.append("rec_flip")
                }
                if session.picked == nil {
                    add("rec_note", "Callout(\(s("info")), \(s("You pick")), \(s("A recommendation is not approval. Pick by voice or with a Pick button.")))")
                    children.append("rec_note")
                }
            case "options":
                children = [heading(anchor, "Pick one")]
                var rows: [String] = []
                for (index, option) in session.options.enumerated() {
                    let id = "op_\(index + 1)"
                    let mark = option.id == session.recommended ? "Recommended. " : ""
                    let detail = mark + [option.summary, "Gives up: " + option.givesUp, "Undo: " + option.undo]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                    button(id, option.id + ": " + option.title, detail, "Pick", pickWords(option))
                    rows.append(id)
                }
                if session.runnable, session.experiments.isEmpty {
                    button("op_run", "Run the options", "Each option runs as its own read-only experiment.", "Run", runWords)
                    rows.append("op_run")
                }
                if session.flip?.hasNumber == true {
                    button("op_flip", "Show where it flips", "On the whiteboard: the number that changes the answer.", "Show", flipWords)
                    rows.append("op_flip")
                }
                add("op_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("op_list")
            case "run":
                children = [heading(anchor, "Experiments")]
                var rows: [String] = []
                for (index, run) in session.experiments.enumerated() {
                    let id = "run_\(index + 1)"
                    let (detail, tone) = switch run.status {
                    case .running: ("Running, read-only.", "neutral")
                    case .done: (run.summary.isEmpty ? "Done." : run.summary, "good")
                    case .failed: (run.summary.isEmpty ? "Did not finish." : run.summary, "warning")
                    }
                    add(id, "TaggedItem(\(s(run.option)), \(s(detail)), \(s(tone)))")
                    rows.append(id)
                }
                add("run_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("run_list")
            case "evidence":
                children = [heading(anchor, "The evidence for each criterion")]
                var rows: [String] = []
                for criterion in session.ranked {
                    let id = "ev_\(rows.count + 1)"
                    let source = criterion.sourceRef.isEmpty ? criterion.sourceKind : criterion.sourceKind + ": " + criterion.sourceRef
                    let cells = session.options.compactMap { option in
                        session.cell(option.id, criterion.id).map { option.id + ": " + ($0.evidence.isEmpty ? "estimate" : $0.evidence) }
                    }
                    add(id, "TaggedItem(\(s(criterion.name)), \(s((["Source: " + source] + cells).joined(separator: " · "))), \(s("neutral")))")
                    rows.append(id)
                }
                for (index, fact) in session.notVerified.enumerated() {
                    let id = "nv_\(index + 1)"
                    add(id, "TaggedItem(\(s("Not verified")), \(s(fact)), \(s("warning")))")
                    rows.append(id)
                }
                add("ev_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("ev_list")
            case "for-customer":
                children = [heading(anchor, "For the customer")]
                if session.customerSummary.isEmpty {
                    add("cu_wait", "Prose(\(s(session.layerInFlight == "for-customer" ? "Writing the version for the customer…" : "Not written yet.")))")
                    children.append("cu_wait")
                } else {
                    add("cu_text", "Prose(\(s(session.customerSummary)))")
                    children.append("cu_text")
                    var rows: [String] = []
                    for (index, point) in session.customerPoints.enumerated() {
                        let id = "cu_\(index + 1)"
                        add(id, "TaggedItem(\(s("•")), \(s(point)), \(s("neutral")))")
                        rows.append(id)
                    }
                    if !rows.isEmpty {
                        add("cu_list", "ListBlock(\(OpenUILang.list(rows)))")
                        children.append("cu_list")
                    }
                }
            case "questions":
                children = [heading(anchor, "Questions you might ask")]
                var rows: [String] = []
                for (index, question) in session.questions.enumerated() {
                    let id = "qa_\(index + 1)"
                    button(id, question, "", "Ask", question)
                    rows.append(id)
                }
                if let layer = session.nextLayer, let words = layerWords[layer], session.criteriaConfirmed {
                    button("qa_layer", words.replacingOccurrences(of: ".", with: ""), "One layer deeper.", "Show", words)
                    rows.append("qa_layer")
                }
                add("qa_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("qa_list")
            case "status":
                children = [heading(anchor, "Status")]
                add("status_text", "Prose(\(s(statusLine(session))))")
                children.append("status_text")
                if session.phase == .picked {
                    button("status_hand", "Hand the pick to an agent run", "The pick becomes the brief, marked as your decision.",
                           "Hand off", handOffWords)
                    add("status_list", "ListBlock(\(OpenUILang.list(["status_hand"])))")
                    children.append("status_list")
                }
            default:
                continue
            }
            let part = "p_" + key
            add(part, "Part(\(s(anchor)), \(OpenUILang.list(children)))")
            root.append(part)
        }
        return ([OpenUILang.statement("root", "Card(\(OpenUILang.list(root)))")] + statements).joined(separator: "\n")
    }

    public static func statusLine(_ session: DecisionSession) -> String {
        guard let picked = session.picked.flatMap(session.option) else {
            return session.phase == .handedOff ? "Handed to the agent run." : ""
        }
        var line = "You picked \(picked.id): \(picked.title)."
        if let path = session.loggedPath { line += " Logged in \(path)." }
        else if session.logFailed { line += " It stays on the board; the decision log could not be written." }
        if session.phase == .handedOff { line += " Handed to the agent run." }
        return line
    }

    public static let droppedLine = "Dropped — nothing was picked"

    public static func droppedText(title: String) -> String {
        [OpenUILang.statement("root", "Card(\(OpenUILang.list(["header"])))"),
         OpenUILang.statement("header", "CardHeader(\(OpenUILang.string(title)), \(OpenUILang.string(droppedLine)))")]
            .joined(separator: "\n")
    }

    /// `.bicycle/decisions.md`, in the `Resources/Skills/decision-log` format.
    public static func logRow(_ session: DecisionSession, at date: Date = Date()) -> String? {
        guard let picked = session.picked.flatMap(session.option) else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        func cell(_ text: String) -> String {
            text.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
        }
        let why = session.pickedBy == "recommended"
            ? "Took the recommendation: " + session.recommendedWhy
            : (session.pickWords.isEmpty ? "The person's pick." : "In the person's words: \"" + session.pickWords + "\"")
        var evidence = ["Decide island \(session.islandID ?? "none")"]
        let measured = session.cells.filter { $0.option == picked.id && $0.measured }.map { "\($0.criterion)=\($0.value) (\($0.evidence))" }
        evidence += measured.isEmpty ? session.ranked.prefix(2).map { "\($0.name): \($0.sourceKind)" + ($0.sourceRef.isEmpty ? "" : " \($0.sourceRef)") } : measured
        let result = session.outcomeCheck.isEmpty ? "open" : "open; check: " + session.outcomeCheck
            + (session.outcomeBy.isEmpty ? "" : " by " + session.outcomeBy)
        let cost = picked.undo == "hard" ? "hard to undo" + (picked.undoWhy.isEmpty ? "" : ": " + picked.undoWhy)
            : "easy to undo" + (picked.undoWhy.isEmpty ? "" : ": " + picked.undoWhy)
        let what = "Picked \(picked.id) (\(picked.title)) for: \(session.question.isEmpty ? session.request : session.question)"
            + " Gives up: \(picked.givesUp)"
        return "| " + [formatter.string(from: date), "person", what, why, evidence.joined(separator: "; "), result, cost]
            .map(cell).joined(separator: " | ") + " |"
    }

    public static let logHeader = "# Decision log\n\n| time | who | what | why | evidence | result | cost if wrong |\n"
        + "|------|-----|------|-----|----------|--------|---------------|\n"
}
