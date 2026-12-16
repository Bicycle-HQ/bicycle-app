import Base
import Foundation

// An amendment rewrites only the sections it changes; each starts with an `AMEND:` line naming its place.

/// The island outline for an amendment prompt, and the targeted reply
/// applied to the document.
enum IslandAmendOps {
    static let marker = "AMEND:"

    /// Characters.
    static let summaryLimit = 160

    enum Place: Equatable {
        case after(String)
        case before(String)
        case atEnd
        case replace(String)

        var kind: String {
            if case .replace = self { return "replace" }
            return "insert"
        }
    }

    struct Op: Equatable {
        var place: Place
        var lines: [String]
    }

    enum Applied: Equatable {
        /// `sections` names the root children each op put in or replaced.
        case applied(text: String, sections: [String], kinds: [String], skipped: [String])
        case notApplied(reason: String)
    }

    // MARK: - Reading a document

    static func lineMap(_ document: String) -> [String: String] {
        var byID: [String: String] = [:]
        for raw in document.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if let id = OpenUILang.statementID(of: line), byID[id] == nil { byID[id] = line }
        }
        return byID
    }

    static func rootChildren(_ document: String) -> [String] {
        guard let line = document.split(separator: "\n").map(String.init)
            .first(where: { OpenUILang.statementID(of: $0) == "root" }) else { return [] }
        return children(ofRootLine: line)
    }

    static func children(ofRootLine line: String) -> [String] {
        guard let open = line.range(of: "Card(["),
              let close = line[open.upperBound...].firstIndex(of: "]") else { return [] }
        return line[open.upperBound..<close].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func rewritingRoot(_ line: String, _ transform: ([String]) -> [String]) -> String {
        guard let open = line.range(of: "Card(["),
              let close = line[open.upperBound...].firstIndex(of: "]") else { return line }
        let row = children(ofRootLine: line)
        return String(line[..<open.upperBound]) + transform(row).joined(separator: ", ") + String(line[close...])
    }

    /// `id` and every statement it holds, through `lines`.
    static func subtree(_ id: String, _ lines: [String: String]) -> Set<String> {
        var seen: Set<String> = []
        var queue = [id]
        while let next = queue.popLast() {
            guard seen.insert(next).inserted, let line = lines[next] else { continue }
            queue.append(contentsOf: OpenUILang.referencedIDs(in: line))
        }
        return seen.filter { lines[$0] != nil }
    }

    static func literals(_ line: String) -> [String] {
        var out: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        for character in line {
            if quoted {
                if escaped {
                    current.append(character == "n" ? " " : character)
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    quoted = false
                    out.append(current)
                    current = ""
                } else {
                    current.append(character)
                }
            } else if character == "\"" {
                quoted = true
            }
        }
        return out
    }

    /// The component a statement calls: `Part` for `gist = Part("gist", [...])`.
    static func component(_ line: String) -> String {
        guard let equals = line.firstIndex(of: "=") else { return "" }
        let expression = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        guard let open = expression.firstIndex(of: "(") else { return "" }
        return String(expression[..<open]).trimmingCharacters(in: .whitespaces)
    }

    static func partAnchor(_ line: String) -> String? {
        component(line) == "Part" ? literals(line).first : nil
    }

    /// Accepts a root child id, a `Part` anchor (with or without `#`), or any statement id.
    static func section(named raw: String, in document: String) -> String? {
        let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: " #`\"'.,:;()[]"))
        guard !name.isEmpty else { return nil }
        let row = rootChildren(document)
        let lines = lineMap(document)
        if row.contains(name) { return name }
        if let byAnchor = row.first(where: { lines[$0].flatMap(partAnchor) == name }) { return byAnchor }
        guard lines[name] != nil else { return nil }
        return row.first { subtree($0, lines).contains(name) }
    }

    // MARK: - The outline in the prompt

    /// The section holding the anchored block, and every section the request names as `#anchor`.
    static func targetedSections(in document: String, question: String, anchorBlockID: String?) -> [String] {
        let row = rootChildren(document)
        let lines = lineMap(document)
        var targeted: [String] = []
        if let anchorBlockID, let held = section(named: anchorBlockID, in: document) {
            targeted.append(held)
        }
        for id in row where !targeted.contains(id) {
            if let anchor = lines[id].flatMap(partAnchor), question.contains("#" + anchor) {
                targeted.append(id)
            }
        }
        return targeted
    }

    static func outlineLine(_ id: String, document: String, lines: [String: String], order: [String]) -> String {
        guard let line = lines[id] else { return "- \(id)" }
        let held = subtree(id, lines)
        let reading = order.filter { held.contains($0) }
        var head = "- \(id): \(component(line))"
        if let anchor = partAnchor(line) { head += " \"\(anchor)\"" }
        let ownChildren = reading.filter { child in
            child != id && OpenUILang.referencedIDs(in: line).contains(child)
        }
        if !ownChildren.isEmpty {
            head += " [" + ownChildren.map { "\($0) \(lines[$0].map(component) ?? "")" }
                .joined(separator: ", ") + "]"
        }
        let headerLine = reading.compactMap { lines[$0] }.first { component($0) == "CardHeader" }
        let title = headerLine.flatMap { literals($0).first } ?? ""
        var summary = ""
        for child in reading {
            guard let childLine = lines[child], component(childLine) != "CardHeader",
                  component(childLine) != "Part" else { continue }
            if let found = literals(childLine).first(where: { literal in literal.contains(" ") && literal != title }) {
                summary = firstSentence(found)
                break
            }
        }
        var tail: [String] = []
        if !title.isEmpty { tail.append("\"\(title)\"") }
        if !summary.isEmpty { tail.append(summary) }
        return tail.isEmpty ? head : head + " — " + tail.joined(separator: ": ")
    }

    static func firstSentence(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        let sentence = flat.range(of: ". ").map { String(flat[..<$0.lowerBound]) + "." } ?? flat
        return sentence.count > summaryLimit ? String(sentence.prefix(summaryLimit)) + "…" : sentence
    }

    /// The outline, the full text of the targeted sections, and every id in use.
    static func promptBlock(document: String, question: String, anchorBlockID: String?)
        -> (text: String, full: [String])
    {
        let lines = lineMap(document)
        let order = OpenUILang.readingOrder(document)
        let row = rootChildren(document)
        let full = targetedSections(in: document, question: question, anchorBlockID: anchorBlockID)
        var parts = ["The island, as an outline of root's sections in order:"]
        parts.append(row.map { outlineLine($0, document: document, lines: lines, order: order) }
            .joined(separator: "\n"))
        if !full.isEmpty {
            var given: [String] = []
            for id in full {
                let held = subtree(id, lines)
                given += order.filter { held.contains($0) }.compactMap { lines[$0] }
            }
            parts.append("The sections this request is about, in full (" + full.joined(separator: ", ") + "):\n```\n"
                         + given.joined(separator: "\n") + "\n```")
        }
        parts.append("Identifiers already in use (never define one of these in a new section): "
                     + OpenUILang.statementIDs(in: document).joined(separator: ", "))
        return (parts.joined(separator: "\n\n"), full)
    }

    // MARK: - Reading the reply

    /// `nil` when the reply has no `AMEND:` line. A `root` statement is dropped: code owns the root's row.
    static func ops(in reply: String) -> [Op]? {
        var ops: [Op] = []
        var leading: [String] = []
        for raw in reply.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let unticked = line.trimmingCharacters(in: CharacterSet(charactersIn: "`*"))
            if unticked.uppercased().hasPrefix(marker) {
                ops.append(Op(place: place(String(unticked.dropFirst(marker.count))), lines: []))
            } else if let id = OpenUILang.statementID(of: line), id != "root" {
                if ops.isEmpty { leading.append(line) } else { ops[ops.count - 1].lines.append(line) }
            }
        }
        guard !ops.isEmpty else { return nil }
        ops[0].lines = leading + ops[0].lines
        return ops
    }

    static func place(_ text: String) -> Place {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let lower = words.map { $0.lowercased() }
        func target(after index: Int) -> String? { index < words.count ? words[index] : nil }
        if let at = lower.firstIndex(of: "replace"), let id = target(after: at + 1) { return .replace(id) }
        if let at = lower.firstIndex(of: "after"), let id = target(after: at + 1) { return .after(id) }
        if let at = lower.firstIndex(of: "before"), let id = target(after: at + 1) { return .before(id) }
        return .atEnd
    }

    // MARK: - Applying the reply

    /// Renames outside string literals; a callee (a name followed by `(`) is never renamed.
    static func renaming(_ names: [String: String], in line: String) -> String {
        renaming(in: line) { names[$0] }
    }

    /// `rename` is called once per occurrence, in reading order; callees are never passed.
    static func renaming(in line: String, _ rename: (String) -> String?) -> String {
        var out = ""
        var token = ""
        var quoted = false
        var escaped = false
        let characters = Array(line)
        func flush(next: Character?) {
            if !token.isEmpty {
                out += (next != "(" ? rename(token) : nil) ?? token
                token = ""
            }
        }
        for (index, character) in characters.enumerated() {
            if quoted {
                out.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
                continue
            }
            if character.isLetter || character.isNumber || character == "_" {
                token.append(character)
                continue
            }
            var next: Character? = character
            if character == " " {
                next = characters[(index + 1)...].first { $0 != " " }
            }
            flush(next: next)
            if character == "\"" { quoted = true }
            out.append(character)
        }
        flush(next: nil)
        return out
    }

    // MARK: - The NEEDS second pass

    /// The first pass's sections that say what is still unknown: each holds a warning `Callout`.
    static func waitingSections(in document: String) -> [String] {
        let lines = lineMap(document)
        return rootChildren(document).filter { id in
            subtree(id, lines).contains { held in
                guard let line = lines[held] else { return false }
                return component(line) == "Callout" && literals(line).first == "warning"
            }
        }
    }

    /// The one shape a NEEDS second pass returns; `addingSections` checks exactly this.
    static func additionsLine(for document: String) -> String {
        let waiting = waitingSections(in: document)
        let replaces = waiting.isEmpty ? "" : " When the answer settles what a section says is still unknown ("
            + waiting.joined(separator: ", ") + "), replace that section whole: start it with the line `\(marker) replace <its id>`."
        return "Reply with only the sections the answer adds or settles. Start each new one with the line "
            + "`\(marker) insert at end`, then its statements, with new identifiers only.\(replaces) Never write `root`, "
            + "and never repeat or change any other block of the current document."
    }

    /// The second pass merged onto the landed document; a change to any section but a waiting one, or a merge that does not render, is refused.
    static func addingSections(_ reply: String, to document: String) -> Applied {
        let applied = applying(reply, to: document, insertsAtEnd: true)
        guard case let .applied(text, _, _, _) = applied else { return applied }
        let waiting = Set(waitingSections(in: document))
        let before = lineMap(document)
        let after = lineMap(text)
        let changed = rootChildren(document).contains { id in
            !waiting.contains(id) && subtree(id, before).contains { before[$0] != after[$0] }
        }
        if changed { return .notApplied(reason: "changes_a_section") }
        let errors = AuthoringCoordinator.structuralErrors(in: text)
        return errors.isEmpty ? applied : .notApplied(reason: errors.joined(separator: "; "))
    }

    /// An op that cannot apply is skipped and named; the rest still land. `insertsAtEnd`: house rule 10.
    static func applying(_ reply: String, to document: String, insertsAtEnd: Bool = false,
                         fallbackAfter: String? = nil) -> Applied {
        guard let ops = ops(in: reply) else { return .notApplied(reason: "no_amend_lines") }
        var text = document
        var sections: [String] = []
        var kinds: [String] = []
        var skipped: [String] = []
        for (index, op) in ops.enumerated() {
            switch apply(op, to: text, insertsAtEnd: insertsAtEnd, fallbackAfter: fallbackAfter) {
            case let .success(result):
                text = result.text
                sections += result.sections
                kinds.append(op.place.kind)
            case let .failure(problem):
                skipped.append("op\(index + 1):\(problem.reason)")
            }
        }
        guard !kinds.isEmpty else {
            return .notApplied(reason: skipped.isEmpty ? "no_ops" : skipped.joined(separator: ","))
        }
        guard text != document else { return .notApplied(reason: "no_change") }
        return .applied(text: text, sections: sections, kinds: kinds, skipped: skipped)
    }

    struct Problem: Error, Equatable { let reason: String }

    static func apply(_ op: Op, to document: String, insertsAtEnd: Bool, fallbackAfter: String?)
        -> Result<(text: String, sections: [String]), Problem>
    {
        var lines = document.components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        guard let rootAt = lines.firstIndex(where: { OpenUILang.statementID(of: $0) == "root" }),
              lines[rootAt].contains("Card([") else { return .failure(Problem(reason: "no_root")) }
        let before = lineMap(document)
        let row = children(ofRootLine: lines[rootAt])

        var replaced: String?
        var held: Set<String> = []
        if case let .replace(name) = op.place, let id = section(named: name, in: document) {
            replaced = id
        } else if case .replace = op.place {
            // A replace whose target is not on the island is an insert.
        } else {
            // An island holds each anchor once, so inserting an existing `Part` anchor rewrites that section.
            let anchors = op.lines.compactMap(partAnchor)
            replaced = row.first { id in
                guard let anchor = before[id].flatMap(partAnchor) else { return false }
                return anchors.contains(anchor)
            }
        }
        if let replaced { held = subtree(replaced, before) }

        // The reply's statements, one per id, the first definition kept.
        var group: [String] = []
        var groupIDs: [String] = []
        for line in op.lines {
            guard let id = OpenUILang.statementID(of: line), !groupIDs.contains(id) else { continue }
            group.append(line)
            groupIDs.append(id)
        }
        guard !group.isEmpty else { return .failure(Problem(reason: "no_statements")) }

        // A repeated id outside the replaced section is dropped, a different line gets a new id; other root children change only through their own op.
        var namedInGroup = Set<String>()
        for (offset, id) in groupIDs.enumerated() {
            namedInGroup.formUnion(OpenUILang.referencedIDs(in: group[offset]).subtracting([id]))
        }
        var renames: [String: String] = [:]
        var taken = Set(before.keys).union(groupIDs)
        var repeats: Set<String> = []
        for (offset, id) in groupIDs.enumerated() where before[id] != nil && !held.contains(id) {
            if before[id] == group[offset] || row.contains(id) || !namedInGroup.contains(id) {
                repeats.insert(id)
            } else {
                var n = 2
                while taken.contains("\(id)\(n)") { n += 1 }
                renames[id] = "\(id)\(n)"
                taken.insert("\(id)\(n)")
            }
        }
        var written: [(id: String, line: String)] = []
        for (offset, id) in groupIDs.enumerated() where !repeats.contains(id) {
            let line = renames.isEmpty ? group[offset] : renaming(renames, in: group[offset])
            written.append((id: renames[id] ?? id, line: line))
        }
        guard !written.isEmpty else { return .failure(Problem(reason: "only_repeats")) }

        let writtenIDs = written.map(\.id)
        var heldByGroup = Set<String>()
        for entry in written {
            heldByGroup.formUnion(OpenUILang.referencedIDs(in: entry.line).subtracting([entry.id]))
        }
        let tops = writtenIDs.filter { !heldByGroup.contains($0) }

        // Every name the new lines use must be defined after the op.
        let defined = Set(before.keys).union(writtenIDs)
        let undefined = OpenUILang.referencedIDs(in: written.map(\.line).joined(separator: "\n"))
            .subtracting(defined)
        guard undefined.isEmpty else {
            return .failure(Problem(reason: "undefined_" + undefined.sorted().prefix(3).joined(separator: "_")))
        }

        // The lines: a statement of the replaced section is rewritten where
        // it stands; every other new statement goes at the end.
        for entry in written {
            if held.contains(entry.id), let at = lines.firstIndex(where: { OpenUILang.statementID(of: $0) == entry.id }) {
                lines[at] = entry.line
            } else {
                lines.append(entry.line)
            }
        }

        var newRow = row
        var placedSections: [String] = []
        if let replaced {
            let entries = tops.filter { !row.contains($0) || $0 == replaced }
            if let at = newRow.firstIndex(of: replaced) {
                newRow.remove(at: at)
                newRow.insert(contentsOf: entries.isEmpty ? [replaced] : entries, at: at)
            }
            placedSections = entries.isEmpty ? [replaced] : entries
        } else {
            let entries = tops.filter { !row.contains($0) }
            guard !entries.isEmpty else { return .failure(Problem(reason: "nothing_to_place")) }
            var at: Int?
            if !insertsAtEnd {
                switch op.place {
                case let .after(name):
                    at = section(named: name, in: document).flatMap { newRow.firstIndex(of: $0) }.map { $0 + 1 }
                case let .before(name):
                    at = section(named: name, in: document).flatMap { newRow.firstIndex(of: $0) }
                case .replace, .atEnd:
                    at = nil
                }
                var namesEnd = false
                if case .atEnd = op.place { namesEnd = true }
                if at == nil, !namesEnd, let fallbackAfter,
                   let found = section(named: fallbackAfter, in: document).flatMap({ newRow.firstIndex(of: $0) }) {
                    at = found + 1
                }
            }
            // The end of the row stays before a trailing `asked` or `followUps`.
            var end = newRow.endIndex
            while end > newRow.startIndex, ["asked", "followUps"].contains(newRow[end - 1]) { end -= 1 }
            newRow.insert(contentsOf: entries, at: at ?? end)
            placedSections = entries
        }
        lines[rootAt] = rewritingRoot(lines[rootAt]) { _ in newRow }

        // Unreachable statements of the replaced section come off; `keepingFigures` puts figures back.
        if replaced != nil {
            let after = lineMap(lines.joined(separator: "\n"))
            let reached = subtree("root", after)
            let gone = held.subtracting(reached).subtracting(writtenIDs)
            if !gone.isEmpty {
                lines.removeAll { OpenUILang.statementID(of: $0).map(gone.contains) ?? false }
            }
        }
        return .success((text: lines.joined(separator: "\n"), sections: placedSections))
    }
}
