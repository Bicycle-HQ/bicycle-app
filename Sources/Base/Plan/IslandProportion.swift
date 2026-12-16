import Foundation

/// A pack island is sized to its source: over the limit, the sections that matter least are removed.
/// Core sections and every section the person asked for are always kept.
public enum IslandProportion {

    public static let kept: Set<String> = ["eli5", "gist", "summary", "first-pass", "before-after", "changes",
                                           "verified", "questions", "follow-ups", "plan",
                                           // Read's first pass and learn's example stay whole.
                                           "kind", "problem", "how-it-works", "claims", "weak-spots", "example"]
    /// Sections the person asked for: never trimmed, never counted.
    public static let askedPrefixes = ["ask-", "code-", "what-if-", "pass-", "layer-"]
    /// Trimmed first, in this order; any other section after these, last first.
    public static let dropOrder = ["map", "source-code", "blast-radius", "why", "experience", "builds-on"]

    public static func limit(_ size: SourceSize) -> Int {
        switch size {
        case let .lines(n): return n <= 120 ? 5 : (n <= 400 ? 7 : 9)
        case let .words(n): return n <= 2_500 ? 7 : (n <= 8_000 ? 8 : 10)
        }
    }

    public enum SourceSize: Sendable, Equatable {
        case lines(Int)
        case words(Int)

        public var traceName: String {
            switch self {
            case let .lines(n): return "\(n)_lines"
            case let .words(n): return "\(n)_words"
            }
        }
    }

    public static func size(of record: SourceRecord) -> SourceSize {
        if record.isCode {
            return .lines(record.units(of: .hunk).reduce(0) { $0 + ($1.changed?.count ?? 0) })
        }
        let words = record.data.chunks.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        return .words(words)
    }

    /// The line is `nil` when the island is not a pack island or no source is held. `protected`: this turn's sections.
    public static func apply(_ text: String, islandID: String, boardID: UUID,
                             protected: Set<String> = []) -> (text: String, line: String?) {
        let registry = PresentationSkillRegistry.shared
        guard let skillID = registry.islandSkill(islandID),
              let record = SourceRecordStore.shared.record(board: boardID) else { return (text, nil) }
        let size = size(of: record)
        let layers = Set(registry.skill(skillID)?.presentation.layers ?? [])
        return trimmed(text, limit: limit(size), source: size.traceName, protected: protected.union(layers))
    }

    /// What an amend added this turn.
    public static func newSections(in text: String, since previous: String) -> Set<String> {
        let before = Set(rootParts(previous)?.parts.map(\.anchor) ?? [])
        return Set((rootParts(text)?.parts.map(\.anchor) ?? []).filter { !before.contains($0) })
    }

    /// In order, with their ids.
    static func rootParts(_ text: String) -> (rootLine: String, parts: [(id: String, anchor: String)])? {
        let lines = statementLines(text)
        guard let root = lines["root"] else { return nil }
        let parts = bracketIDs(root).compactMap { id -> (String, String)? in
            guard let line = lines[id], let anchor = partAnchor(line) else { return nil }
            return (id, anchor)
        }
        return (root, parts)
    }

    public static func trimmed(_ text: String, limit: Int, source: String,
                               protected: Set<String> = []) -> (text: String, line: String?) {
        guard let (rootLine, parts) = rootParts(text) else { return (text, nil) }
        let counted = parts.filter { part in
            !askedPrefixes.contains { part.anchor.hasPrefix($0) } && !protected.contains(part.anchor)
        }
        var over = counted.count - limit
        let kept = parts.map(\.anchor).filter { protected.contains($0) }
        var line = "island size source=\(source) sections=\(counted.count) limit=\(limit)"
            + " protected=\(kept.isEmpty ? "none" : kept.joined(separator: ","))"
        guard over > 0 else { return (text, line + " trimmed=none") }
        let droppable = counted.filter { !Self.kept.contains($0.anchor) }
        var order = dropOrder.compactMap { anchor in droppable.first { $0.anchor == anchor } }
        // Then unrequested sections, oldest first: a later root child is more likely what was asked.
        order += droppable.filter { part in !order.contains { $0.id == part.id } }
        var dropped: [(id: String, anchor: String)] = []
        for part in order where over > 0 {
            dropped.append(part)
            over -= 1
        }
        guard !dropped.isEmpty else { return (text, line + " trimmed=none kept_all=yes") }
        let dropIDs = Set(dropped.map(\.id))
        let newRoot = rootLine.replacingOccurrences(
            of: #"\b("# + dropIDs.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + #")\b\s*,?\s*"#,
            with: "", options: .regularExpression)
            .replacingOccurrences(of: #",\s*\]"#, with: "]", options: .regularExpression)
        var result = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .map { statementID(of: $0) == "root" ? newRoot : $0 }.joined(separator: "\n")
        result = collected(result)
        line += " trimmed=\(dropped.map(\.anchor).joined(separator: ","))"
        return (result, line)
    }

    /// Drops statements nothing reachable from `root` names.
    static func collected(_ text: String) -> String {
        let lines = statementLines(text)
        guard lines["root"] != nil else { return text }
        var reachable: Set<String> = ["root"]
        var queue = ["root"]
        while let id = queue.popLast() {
            guard let line = lines[id], let equals = line.firstIndex(of: "=") else { continue }
            let rhs = line[line.index(after: equals)...]
            for token in identifiers(String(rhs)) where lines[token] != nil && !reachable.contains(token) {
                reachable.insert(token)
                queue.append(token)
            }
        }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { raw in
            guard let id = statementID(of: raw) else { return true }
            return reachable.contains(id)
        }.joined(separator: "\n")
    }

    // MARK: Parsing

    static func statementID(of line: String) -> String? { OpenUILang.statementID(of: line) }

    static func statementLines(_ text: String) -> [String: String] {
        var lines: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            if let id = statementID(of: line), lines[id] == nil { lines[id] = line }
        }
        return lines
    }

    static func partAnchor(_ line: String) -> String? {
        guard let open = line.range(of: "= Part(\"") else { return nil }
        let rest = line[open.upperBound...]
        return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
    }

    /// In the first bracket list of `line` (the root's children).
    static func bracketIDs(_ line: String) -> [String] {
        guard let open = line.firstIndex(of: "["), let close = line[open...].firstIndex(of: "]") else { return [] }
        return line[line.index(after: open)..<close].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("\"") }
    }

    /// Outside string literals.
    static func identifiers(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inString = false
        var escaped = false
        for char in text {
            if inString {
                if escaped { escaped = false } else if char == "\\" { escaped = true } else if char == "\"" { inString = false }
                continue
            }
            if char == "\"" {
                inString = true
                if !current.isEmpty { result.append(current); current = "" }
                continue
            }
            if char.isLetter || char.isNumber || char == "_" {
                current.append(char)
            } else if !current.isEmpty {
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
