import Foundation

/// A line ```plan-field <name>, the field's JSON value, then ```. Read from the deep run's stream and
/// its final report; the working island never shows a block, only "Writing: claims".
public enum PlanFieldBlocks {
    public static let open = "```plan-field"
    public static let close = "```"

    /// `rest` may hold a block still being written.
    public static func parse(_ buffer: String) -> (fields: [(name: String, json: String)], rest: String) {
        var fields: [(name: String, json: String)] = []
        var rest = Substring(buffer)
        while let start = rest.range(of: open) {
            let afterOpen = rest[start.upperBound...]
            guard let lineEnd = afterOpen.firstIndex(of: "\n"),
                  let end = afterOpen[lineEnd...].range(of: "\n" + close) else {
                return (fields, String(rest[start.lowerBound...]))
            }
            let name = afterOpen[..<lineEnd].trimmingCharacters(in: .whitespaces)
            let json = afterOpen[afterOpen.index(after: lineEnd)..<end.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { fields.append((name, json)) }
            rest = afterOpen[end.upperBound...]
        }
        return (fields, "")
    }

    /// Blocks whose JSON parses; a field written twice keeps its last value.
    public static func values(in text: String) -> [String: Any] {
        guard text.contains(open) else { return [:] }
        var found: [String: Any] = [:]
        for field in parse(text).fields {
            guard let value = try? JSONSerialization.jsonObject(with: Data(field.json.utf8),
                                                               options: [.fragmentsAllowed]) else { continue }
            found[field.name] = value
        }
        return found
    }

    /// Takes out complete and still-open blocks; `fields` are their names in order.
    public static func stripped(_ text: String) -> (prose: String, fields: [String]) {
        guard text.contains(open) else { return (text, []) }
        var prose = ""
        var names: [String] = []
        var rest = Substring(text)
        while let start = rest.range(of: open) {
            prose += rest[..<start.lowerBound]
            let afterOpen = rest[start.upperBound...]
            let lineEnd = afterOpen.firstIndex(of: "\n") ?? afterOpen.endIndex
            let name = afterOpen[..<lineEnd].trimmingCharacters(in: .whitespaces)
            // A block still open has a name cut short; keep only a whole word.
            if !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
                names.append(name)
            }
            guard lineEnd < afterOpen.endIndex,
                  let end = afterOpen[lineEnd...].range(of: "\n" + close) else {
                rest = afterOpen[afterOpen.endIndex...]
                break
            }
            rest = afterOpen[end.upperBound...]
        }
        prose += rest
        return (prose.trimmingCharacters(in: .whitespacesAndNewlines), names)
    }

    /// `how_it_works` is "how it works".
    public static func humanized(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
    }

    /// Only the field being written now (the last block): listing every field read as noise.
    public static func status(_ fields: [String]) -> String {
        guard let last = fields.last else { return "Writing the plan" }
        return "Writing: " + humanized(last)
    }

    /// Text that holds a block shows only the status. With `fieldsOnly`, text with no block shows nothing. Raw JSON never shows.
    public static func display(_ text: String, fieldsOnly: Bool = false) -> String? {
        let (prose, fields) = stripped(text)
        if !fields.isEmpty || text.contains(open) { return status(fields) }
        if fieldsOnly { return nil }
        let shown = looksLikeJSON(prose) ? "" : prose
        return shown.isEmpty ? nil : shown
    }

    static func looksLikeJSON(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, let last = trimmed.last else { return false }
        if "{[".contains(first), "}]".contains(last) { return true }
        // A JSON tail cut off at the front: `…","strength":"partial"}]`.
        if "}]".contains(last), trimmed.contains("\":") { return true }
        return false
    }

    // MARK: - Merging into a plan

    /// Only `allowed` names. With `overwrite`, existing fields are replaced; else only missing or empty
    /// ones are added. `questions` items, matched by question text, keep keys only the other side has.
    public static func merged(plan: String?, fields: [String: Any], allowed: Set<String>,
                              overwrite: Bool) -> (json: String?, changed: [String]) {
        let wanted = fields.filter { allowed.contains($0.key) && hasContent($0.value) }
        guard !wanted.isEmpty else { return (plan, []) }
        var object = plan.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] } ?? [:]
        var changed: [String] = []
        for (name, value) in wanted.sorted(by: { $0.key < $1.key }) {
            let old = object[name]
            let present = old.map(hasContent) ?? false
            guard overwrite || !present else { continue }
            var next = value
            if name == "questions", let old {
                next = overwrite ? mergedItems(primary: value, secondary: old) : mergedItems(primary: old, secondary: value)
            }
            object[name] = next
            changed.append(name)
        }
        guard !changed.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return (plan, []) }
        return (String(decoding: data, as: UTF8.self), changed)
    }

    static func mergedItems(primary: Any, secondary: Any) -> Any {
        guard let items = primary as? [[String: Any]], let others = secondary as? [[String: Any]] else { return primary }
        return items.map { item -> [String: Any] in
            guard let question = (item["question"] as? String).map(questionKey),
                  let other = others.first(where: { ($0["question"] as? String).map(questionKey) == question })
            else { return item }
            var filled = item
            for (key, value) in other where filled[key] == nil || !hasContent(filled[key]!) { filled[key] = value }
            return filled
        }
    }

    /// Lowercased, spaces folded, end punctuation dropped.
    public static func questionKey(_ question: String) -> String {
        question.lowercased()
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ?.!\"'“”‘’"))
    }

    /// Not null, and not an empty string, list or object.
    public static func hasContent(_ value: Any) -> Bool {
        switch value {
        case is NSNull: false
        case let text as String: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let list as [Any]: !list.isEmpty
        case let object as [String: Any]: !object.isEmpty
        default: true
        }
    }
}
