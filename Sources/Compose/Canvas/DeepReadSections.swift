import Base
import Foundation

// A finished Read deep run shows its whole output, one code-written section per filled field before `#questions`; nothing already there is rewritten.

/// The Read plan's fields, written as island sections by code.
enum DeepReadSections {
    /// The fixed order first; the other filled fields follow in the contract's order.
    static let order = ["how-it-works", "claims", "pass-2", "pass-3",
                        "kind", "problem", "builds-on", "weak-spots", "not-verified"]

    static let fields: [String: [String]] = [
        "how-it-works": ["big_idea", "how_it_works"],
        "claims": ["claims", "back_to_scene"],
        "pass-2": ["pass_2", "terms"],
        "pass-3": ["pass_3"],
        "kind": ["category"],
        "problem": ["problem"],
        "builds-on": ["builds_on"],
        "weak-spots": ["weak_spots"],
        "not-verified": ["not_verified"],
    ]

    static let fallbackTitles: [String: String] = [
        "not-verified": "What the deep read could not check",
    ]

    struct Section: Equatable {
        var anchor: String
        var part: String
        var lines: [String]

        var partID: String { OpenUILang.statementID(of: part) ?? anchor }
        var ids: [String] { [partID] + lines.compactMap(OpenUILang.statementID(of:)) }
        var chars: Int { part.count + lines.reduce(0) { $0 + $1.count + 1 } }
    }

    static func baseID(_ anchor: String) -> String {
        "dr" + anchor.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    struct Writer {
        let base: String
        var lines: [String] = []
        var children: [String] = []
        var count = 0

        init(_ anchor: String) { base = DeepReadSections.baseID(anchor) }

        mutating func child(_ suffix: String, _ expr: String) {
            children.append(base + suffix)
            lines.append(OpenUILang.statement(base + suffix, expr))
        }

        mutating func line(_ suffix: String, _ expr: String) -> String {
            count += 1
            let id = base + suffix + "\(count)"
            lines.append(OpenUILang.statement(id, expr))
            return id
        }

        func section(_ anchor: String) -> Section? {
            guard children.count > 1 else { return nil }
            return Section(anchor: anchor,
                           part: OpenUILang.statement(base, "Part(\(DeepReadSections.q(anchor)), \(OpenUILang.list(children)))"),
                           lines: lines)
        }
    }

    static func q(_ text: String) -> String { OpenUILang.string(text) }

    static func text(_ value: Any?) -> String {
        (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func items(_ value: Any?) -> [[String: Any]] { value as? [[String: Any]] ?? [] }

    static func located(_ text: String, _ location: String) -> String {
        location.isEmpty ? text : text + " (" + location + ")"
    }

    static func section(_ anchor: String, plan: [String: Any], title: String) -> Section? {
        var w = Writer(anchor)
        w.child("Head", "CardHeader(\(q(title)))")
        switch anchor {
        case "how-it-works": howItWorks(&w, plan: plan)
        case "claims": claims(&w, plan: plan)
        case "pass-2": pass2(&w, plan: plan)
        case "pass-3": pass3(&w, plan: plan)
        case "kind":
            let category = plan["category"] as? [String: Any] ?? [:]
            let kind = text(category["kind"])
            guard !kind.isEmpty else { return nil }
            w.child("Callout", "Callout(\"info\", \(q(kind)), \(q(text(category["why"]))))")
            let location = text(category["location"])
            if !location.isEmpty { w.child("Evidence", "Evidence([\(q(location))])") }
        case "problem":
            let problem = text(plan["problem"])
            guard !problem.isEmpty else { return nil }
            w.child("Prose", "Prose(\(q(problem)))")
        case "builds-on":
            let rows = items(plan["builds_on"]).compactMap { item -> String? in
                let work = text(item["work"])
                guard !work.isEmpty else { return nil }
                return "ListItem(\(q(work)), \(q(located(text(item["what"]), text(item["location"])))))"
            }
            list(&w, rows)
        case "weak-spots":
            let rows = items(plan["weak_spots"]).compactMap { item -> String? in
                let body = text(item["text"])
                guard !body.isEmpty else { return nil }
                let kind = text(item["kind"])
                return "TaggedItem(\(q(kind.isEmpty ? "limit" : kind)), \(q(located(body, text(item["location"])))), \"warning\")"
            }
            list(&w, rows)
        case "not-verified":
            let rows = (plan["not_verified"] as? [Any] ?? []).map { text($0) }.filter { !$0.isEmpty }
                .map { "ListItem(\(q($0)))" }
            list(&w, rows)
        default:
            return nil
        }
        return w.section(anchor)
    }

    static func list(_ w: inout Writer, _ rows: [String], suffix: String = "List") {
        guard !rows.isEmpty else { return }
        var ids: [String] = []
        for row in rows { ids.append(w.line("Row", row)) }
        w.child(suffix, "ListBlock(\(OpenUILang.list(ids)))")
    }

    static func table(_ w: inout Writer, _ columns: [(String, [String])], suffix: String) {
        guard let first = columns.first, !first.1.isEmpty else { return }
        var ids: [String] = []
        for column in columns {
            let values = "[" + column.1.map { q($0) }.joined(separator: ", ") + "]"
            ids.append(w.line("Col", "Col(" + q(column.0) + ", " + values + ")"))
        }
        w.child(suffix, "Table(\(OpenUILang.list(ids)))")
    }

    static func claims(_ w: inout Writer, plan: [String: Any]) {
        var rows: [String] = []
        for item in items(plan["claims"]) {
            let claim = text(item["claim"])
            let location = text(item["location"])
            // A claim with no location does not go on the island.
            guard !claim.isEmpty, !location.isEmpty else { continue }
            rows.append("ListItem(\(q(claim)), \(q(text(item["evidence"]))))")
            let strength = text(item["strength"])
            let tone = strength == "strong" ? "good" : strength == "partial" ? "accent" : "warning"
            rows.append("TaggedItem(\(q(strength.isEmpty ? "stated" : strength)), \(q(location)), \(q(tone)))")
        }
        list(&w, rows)
        let back = text(plan["back_to_scene"])
        if !back.isEmpty { w.child("Back", "Prose(\(q(back)))") }
    }

    static func pass2(_ w: inout Writer, plan: [String: Any]) {
        let pass = plan["pass_2"] as? [String: Any] ?? [:]
        let steps = items(pass["argument"]).compactMap { item -> String? in
            let step = text(item["step"])
            guard !step.isEmpty else { return nil }
            return "ListItem(\(q(step)), \(q(text(item["location"]))))"
        }
        list(&w, steps, suffix: "Argument")
        let figures = items(pass["figures"]).filter { !text($0["figure"]).isEmpty }
        table(&w, [("Figure", figures.map { text($0["figure"]) }),
                   ("What it shows", figures.map { text($0["shows"]) })], suffix: "Figures")
        let idea = text(pass["main_idea"])
        if !idea.isEmpty { w.child("Idea", "Callout(\"info\", \"The main idea\", \(q(idea)))") }
        let terms = items(plan["terms"]).filter { !text($0["term"]).isEmpty }
        table(&w, [("Term", terms.map { text($0["term"]) }),
                   ("Meaning", terms.map { text($0["meaning"]) }),
                   ("Where", terms.map { text($0["location"]) })], suffix: "Terms")
    }

    static func pass3(_ w: inout Writer, plan: [String: Any]) {
        let pass = plan["pass_3"] as? [String: Any] ?? [:]
        let rebuilt = text(pass["rebuilt"])
        if !rebuilt.isEmpty { w.child("Rebuilt", "Prose(\(q(rebuilt)))") }
        let assumptions = items(pass["assumptions"]).compactMap { item -> String? in
            let assumption = text(item["assumption"])
            guard !assumption.isEmpty else { return nil }
            return "TaggedItem(\(q(assumption)), \(q(located(text(item["if_false"]), text(item["location"])))), \"warning\")"
        }
        list(&w, assumptions, suffix: "Assumptions")
        let gaps = items(pass["not_tested"]).compactMap { item -> String? in
            let gap = text(item["gap"])
            guard !gap.isEmpty else { return nil }
            return "ListItem(\(q(gap)), \(q(text(item["test"]))))"
        }
        list(&w, gaps, suffix: "Gaps")
        let future = (pass["future"] as? [Any] ?? []).map { text($0) }.filter { !$0.isEmpty }
            .map { "ListItem(\(q($0)))" }
        list(&w, future, suffix: "Future")
    }

    /// A frame keeps only ids the figure has; with no walk left no picture is drawn (a picture goes on the island only when walked).
    static func howItWorks(_ w: inout Writer, plan: [String: Any]) {
        let idea = text(plan["big_idea"])
        if !idea.isEmpty { w.child("Idea", "Prose(\(q(idea)))") }
        let how = plan["how_it_works"] as? [String: Any] ?? [:]
        if let equation = how["equation"] as? [String: Any], !text(equation["latex"]).isEmpty {
            let symbols = items(equation["symbols"]).map { text($0["term"]) + ": " + text($0["meaning"]) }
            let expr = "Equation(" + q(text(equation["latex"])) + ", [" + symbols.map { q($0) }.joined(separator: ", ")
                + "], " + q(text(equation["plain"])) + ", " + q(text(equation["label"])) + ")"
            w.child("Eq", expr)
        }
        let example = text(how["example"])
        if !example.isEmpty { w.child("Example", "Prose(\(q(example)))") }
        let figure = how["figure"] as? [String: Any] ?? [:]
        let nodes = items(figure["nodes"]).filter { !text($0["id"]).isEmpty }
        let nodeIDs = Set(nodes.map { text($0["id"]) })
        let edges = items(figure["edges"]).filter { nodeIDs.contains(text($0["from"])) && nodeIDs.contains(text($0["to"])) }
        let edgeIDs = Set(edges.map { text($0["from"]) + ">" + text($0["to"]) })
        var frames: [(String, [String], [String], String, String)] = []
        for frame in items(how["walk"]) {
            let caption = text(frame["caption"])
            let lit = (frame["lit_nodes"] as? [Any] ?? []).map { text($0) }.filter { nodeIDs.contains($0) }
            let litEdges = (frame["lit_edges"] as? [Any] ?? []).map { text($0) }.filter { edgeIDs.contains($0) }
            guard !caption.isEmpty, !(lit.isEmpty && litEdges.isEmpty) else { continue }
            frames.append((caption, lit, litEdges, text(frame["readout"]), text(frame["carries"])))
        }
        if !nodes.isEmpty, !frames.isEmpty {
            var nodeLines: [String] = []
            for node in nodes {
                let id = text(node["id"])
                let label = text(node["label"]).isEmpty ? id : text(node["label"])
                let expr = "FlowNode(" + q(id) + ", " + q(label) + ", " + q(text(node["detail"])) + ", \"neutral\")"
                nodeLines.append(w.line("Node", expr))
            }
            var edgeLines: [String] = []
            for edge in edges {
                let expr = "FlowEdge(" + q(text(edge["from"])) + ", " + q(text(edge["to"])) + ", "
                    + q(text(edge["carries"])) + ")"
                edgeLines.append(w.line("Edge", expr))
            }
            let title = text(figure["title"])
            let flowExpr = "Flow(" + OpenUILang.list(nodeLines) + ", " + OpenUILang.list(edgeLines) + ", "
                + q(title.isEmpty ? "How it works" : title) + ")"
            let flow = w.line("Flow", flowExpr)
            var frameLines: [String] = []
            for frame in frames {
                let lit = "[" + frame.1.map { q($0) }.joined(separator: ", ") + "]"
                let litEdges = "[" + frame.2.map { q($0) }.joined(separator: ", ") + "]"
                let expr = "Frame(" + q(frame.0) + ", " + lit + ", " + litEdges + ", " + q(frame.3) + ", " + q(frame.4) + ")"
                frameLines.append(w.line("Frame", expr))
            }
            w.child("Loop", "Loop(\"How it works\", [\(flow)], \(OpenUILang.list(frameLines)), 0, \"\")")
        }
        let location = text(how["location"])
        if !location.isEmpty { w.child("Evidence", "Evidence([\(q(location))])") }
    }

    // MARK: - Putting a section on the island

    /// `nil` when the island already has the section, the ids cannot be repaired, or there is no complete root line.
    static func inserting(_ section: Section, into document: String, order: [String] = order) -> String? {
        placing(section, into: document, order: order)?.text
    }

    /// Id clashes are repaired locally before the insert.
    static func placing(_ section: Section, into document: String, order: [String] = order)
        -> (text: String, repair: Repair)? {
        guard !document.contains("Part(\"\(section.anchor)\"") else { return nil }
        let defined = Set(OpenUILang.statementIDs(in: document))
        guard let repaired = repairingIDs(section, taken: defined) else { return nil }
        let (fixed, repair) = repaired
        var lines = document.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let root = lines.firstIndex(where: { OpenUILang.statementID(of: $0) == "root" }),
              let open = lines[root].range(of: "Card(["),
              let close = lines[root][open.upperBound...].firstIndex(of: "]") else { return nil }
        let later = (order.firstIndex(of: fixed.anchor).map { Array(order[(order.index(after: $0))...]) } ?? [])
            + ["questions"]
        var target: String?
        for anchor in later {
            let needle = "Part(\"\(anchor)\""
            if let found = lines.first(where: { $0.contains(needle) }).flatMap({ OpenUILang.statementID(of: $0) }) {
                target = found
                break
            }
        }
        let line = lines[root]
        var children = line[open.upperBound..<close].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let target, let at = children.firstIndex(of: target) {
            children.insert(fixed.partID, at: at)
        } else {
            children.append(fixed.partID)
        }
        lines[root] = String(line[..<open.upperBound]) + children.joined(separator: ", ") + String(line[close...])
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        lines.append(fixed.part)
        lines += fixed.lines
        return (lines.joined(separator: "\n"), repair)
    }

    // MARK: - Local repair of ids

    struct Repair: Equatable {
        var renamed: [String] = []
        var dropped: [String] = []

        var isEmpty: Bool { renamed.isEmpty && dropped.isEmpty }
        var renamedText: String { renamed.isEmpty ? "none" : renamed.joined(separator: ",") }
        var droppedText: String { dropped.isEmpty ? "none" : dropped.joined(separator: ",") }
    }

    /// A repeated identical definition is dropped; names pair with definitions in reading order, and a count mismatch returns `nil`.
    /// A later definition, or one whose id is in `taken`, gets a new id (`id2`, `id3`, …).
    static func repairingIDs(_ section: Section, taken: Set<String>) -> (Section, Repair)? {
        let statements = [section.part] + section.lines
        let defined = statements.map { OpenUILang.statementID(of: $0) }
        var repair = Repair()

        var firstLine: [String: String] = [:]
        var dropped: Set<Int> = []
        for (index, id) in defined.enumerated() {
            guard let id else { continue }
            if let line = firstLine[id] {
                if line == statements[index] {
                    dropped.insert(index)
                    repair.dropped.append(id)
                }
            } else {
                firstLine[id] = statements[index]
            }
        }
        var definitions: [String: [Int]] = [:]
        for (index, id) in defined.enumerated() where !dropped.contains(index) {
            if let id { definitions[id, default: []].append(index) }
        }
        let clashes = definitions.filter { $0.value.count > 1 || taken.contains($0.key) }
        guard !clashes.isEmpty || !dropped.isEmpty else { return (section, repair) }

        var names: [String: Int] = [:]
        for (index, statement) in statements.enumerated() where !dropped.contains(index) {
            _ = IslandAmendOps.renaming(in: right(of: statement)) { token in
                if clashes[token] != nil { names[token, default: 0] += 1 }
                return nil
            }
        }

        var used = taken.union(definitions.keys)
        func fresh(_ id: String) -> String {
            var n = 2
            while used.contains("\(id)\(n)") { n += 1 }
            used.insert("\(id)\(n)")
            return "\(id)\(n)"
        }
        var newIDs: [Int: String] = [:]
        var nameTargets: [String: [String]] = [:]
        for id in clashes.keys.sorted(by: { clashes[$0]![0] < clashes[$1]![0] }) {
            let indices = clashes[id]!
            let count = names[id] ?? 0
            guard indices.count == 1 || count == indices.count else { return nil }
            var targets: [String] = []
            for (position, index) in indices.enumerated() {
                let target = position == 0 && !taken.contains(id) ? id : fresh(id)
                if target != id {
                    newIDs[index] = target
                    repair.renamed.append("\(id)→\(target)")
                }
                targets.append(target)
            }
            nameTargets[id] = targets.count == 1 ? Array(repeating: targets[0], count: count) : targets
        }

        var seen: [String: Int] = [:]
        var rewritten: [String] = []
        for (index, statement) in statements.enumerated() where !dropped.contains(index) {
            let rhs = IslandAmendOps.renaming(in: right(of: statement)) { token in
                guard let targets = nameTargets[token] else { return nil }
                let k = seen[token, default: 0]
                seen[token] = k + 1
                return k < targets.count ? targets[k] : nil
            }
            guard let id = defined[index], newIDs[index] != nil || rhs != right(of: statement) else {
                rewritten.append(statement)
                continue
            }
            rewritten.append(OpenUILang.statement(newIDs[index] ?? id, rhs))
        }
        var repaired = section
        repaired.part = rewritten[0]
        repaired.lines = Array(rewritten.dropFirst())
        return (repaired, repair)
    }

    static func right(of statement: String) -> String {
        guard let equals = statement.firstIndex(of: "=") else { return statement }
        return String(statement[statement.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
    }

    static func replacingGist(_ old: String, with new: String, in document: String) -> String? {
        let from = q(old)
        guard !old.isEmpty, old != new, let range = document.range(of: from) else { return nil }
        var text = document
        text.replaceSubrange(range, with: q(new))
        return text
    }

    // MARK: - The how-it-works section from a model

    static func howItWorksRecipe(_ recipe: String) -> String {
        func slice(from start: String, to end: String) -> String {
            guard let lower = recipe.range(of: start) else { return "" }
            let rest = recipe[lower.lowerBound...]
            let upper = rest.range(of: end)?.lowerBound ?? rest.endIndex
            return String(rest[..<upper]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return [slice(from: "## How to write a walk", to: "## Sections"),
                slice(from: "4. #how-it-works", to: "5. #claims")]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    static func howItWorksSystem(recipe: String) -> String {
        "You write ONE section of an island in openui-lang: `#how-it-works` of a reading of one source. "
            + "Return only statements, one per line, in the form `id = Component(...)`. Nothing else: no "
            + "fence, no comment, no prose outside statements. The section is the statement "
            + "`\(baseID("how-it-works")) = Part(\"how-it-works\", [...])`. Every other id starts with `drHw`. "
            + "Its first child is `drHwHead = CardHeader(<title>)`. Use only the facts in the material. "
            + "Write all text in ASD-STE100 Simplified Technical English.\n\n" + recipe
    }

    static func howItWorksMessage(title: String, bigIdea: String, howItWorks: String, figure: String?) -> String {
        var parts = ["Section title: " + title]
        if !bigIdea.isEmpty { parts.append("big_idea: " + bigIdea) }
        parts.append("how_it_works (JSON):\n" + howItWorks)
        if let figure, !figure.isEmpty { parts.append("The source's own figure: " + figure) }
        return parts.joined(separator: "\n\n")
    }

    /// Checked: one `Part("how-it-works")`, every id starting with `drHw`, every used name defined.
    static func howItWorksSection(fromReply reply: String) -> (section: Section?, problem: String, repair: Repair) {
        let flat = OpenUILang.oneStatementPerLine(reply)
        let lines = flat.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { OpenUILang.statementID(of: $0) != nil }
        let partID = baseID("how-it-works")
        guard let part = lines.first(where: { OpenUILang.statementID(of: $0) == partID }),
              part.contains("Part(\"how-it-works\"") else { return (nil, "no how-it-works part", Repair()) }
        let raw = lines.filter { OpenUILang.statementID(of: $0) != partID }
        guard raw.compactMap(OpenUILang.statementID(of:)).allSatisfy({ $0.hasPrefix("drHw") }) else {
            return (nil, "an id without the drHw prefix", Repair())
        }
        // Repair locally first; call the model again only when the repair fails.
        guard let result = repairingIDs(Section(anchor: "how-it-works", part: part, lines: raw), taken: []) else {
            return (nil, "an id defined twice", Repair())
        }
        let (repaired, repair) = result
        let rest = repaired.lines
        let ids = rest.compactMap(OpenUILang.statementID(of:))
        let named = OpenUILang.referencedIDs(in: ([repaired.part] + rest).joined(separator: "\n"))
        let missing = named.subtracting(ids + [partID])
        guard missing.isEmpty else {
            return (nil, "undefined names \(missing.sorted().prefix(3).joined(separator: ","))", repair)
        }
        guard rest.contains(where: { $0.contains("= Loop(") || $0.contains("= Prose(") }) else {
            return (nil, "no Loop and no Prose", repair)
        }
        return (repaired, "none", repair)
    }
}
