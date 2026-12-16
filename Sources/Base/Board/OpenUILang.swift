import Foundation

/// openui-lang helpers, checked against `web/openui-island/CONTRACT.md`. One statement per physical line.
public enum OpenUILang {
    public static func string(_ s: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(s.count)
        for character in s {
            switch character {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            default: escaped.append(character)
            }
        }
        return "\"" + escaped + "\""
    }

    /// `expr` must be valid openui-lang with no newline.
    public static func statement(_ id: String, _ expr: String) -> String {
        "\(id) = \(expr)"
    }

    public static func list(_ ids: [String]) -> String {
        "[" + ids.joined(separator: ", ") + "]"
    }

    /// Replaces an owned statement and makes it the root card's last child. A document with no complete root is left alone.
    public static func upsertingRootChild(_ id: String, statement: String, in document: String) -> String {
        var lines = document.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.removeAll { statementID(of: $0) == id }
        guard let rootIndex = lines.firstIndex(where: { isCompleteRootCard($0) }) else {
            return document
        }
        lines[rootIndex] = appending(id, toRootLine: removing(id, fromRootLine: lines[rootIndex]))
        lines.append(statement)
        return lines.joined(separator: "\n")
    }

    /// Puts an owned statement first among the root's children (the voice's words above the author's blocks).
    /// With no complete root line yet, shows the owned statement alone.
    public static func leadingRootChild(_ id: String, statement: String, in document: String) -> String {
        var lines = document.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.removeAll { statementID(of: $0) == id }
        guard let rootIndex = lines.firstIndex(where: { isCompleteRootCard($0) }) else {
            return "root = Card(\(list([id])))\n" + statement
        }
        let line = removing(id, fromRootLine: lines[rootIndex])
        if let open = line.range(of: "Card([") {
            let rest = line[open.upperBound...]
            let separator = rest.trimmingCharacters(in: .whitespaces).hasPrefix("]") ? "" : ", "
            lines[rootIndex] = String(line[..<open.upperBound]) + id + separator + rest
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        lines.append(statement)
        return lines.joined(separator: "\n")
    }

    private static func isCompleteRootCard(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let equals = trimmed.firstIndex(of: "="),
              trimmed[trimmed.startIndex..<equals].trimmingCharacters(in: .whitespaces) == "root"
        else { return false }
        let call = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        return call.hasPrefix("Card([") && call.contains("]") && call.hasSuffix(")")
    }

    // Only the first array is Card.children; extra positional arguments must never capture an owned answer.
    private static func appending(_ id: String, toRootLine line: String) -> String {
        guard let open = line.range(of: "Card(["),
              let close = line[open.upperBound...].firstIndex(of: "]") else { return line }
        let before = String(line[..<close])
        let separator = before.trimmingCharacters(in: .whitespaces).hasSuffix("[") ? "" : ", "
        return before + separator + id + String(line[close...])
    }

    /// Removing the owned id first makes a second outcome replace its slot instead of duplicating it.
    private static func removing(_ id: String, fromRootLine line: String) -> String {
        guard let open = line.range(of: "Card(["),
              let close = line[open.upperBound...].firstIndex(of: "]") else { return line }
        let childrenStart = open.upperBound
        guard childrenStart <= close else { return line }
        let children = line[childrenStart..<close]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0 != id }
        return String(line[..<childrenStart]) + children.joined(separator: ", ") + String(line[close...])
    }

    /// Joins statements a model wrapped over several lines: while `(` or `[` is open outside a string, a line break
    /// becomes one space (none next to a bracket). An unclosed call stops at the next line that starts a statement.
    /// `holdingOpenTail`: when streaming, a last statement with an open bracket is left off until it closes.
    public static func oneStatementPerLine(_ text: String, holdingOpenTail: Bool = false) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        var depth = 0
        var quoted = false
        var escaped = false
        // UTF-8 byte offset in `output`.
        var statementStart = 0
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if quoted {
                output.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
                index += 1
                continue
            }
            switch character {
            case "\"":
                quoted = true
            case "(", "[":
                depth += 1
            case ")", "]":
                depth = max(0, depth - 1)
            case "\n" where depth > 0:
                var next = index + 1
                while next < characters.count, characters[next].isWhitespace { next += 1 }
                let rest = characters[next...].prefix { $0 != "\n" }
                if next < characters.count, statementID(of: String(rest)) == nil {
                    let previous = output.last
                    let following = characters[next]
                    if previous != "(", previous != "[", previous != " ",
                       following != ")", following != "]" {
                        output.append(" ")
                    }
                    index = next
                    continue
                }
                if next < characters.count {
                    depth = 0
                } else {
                    break
                }
            default:
                break
            }
            output.append(character)
            if character == "\n", depth == 0 { statementStart = output.utf8.count }
            index += 1
        }
        if holdingOpenTail, depth > 0 || quoted {
            return String(decoding: output.utf8.prefix(statementStart), as: UTF8.self)
        }
        return output
    }

    // MARK: - Reading a document back

    // Line-based: one statement per physical line, so a line's identifier is everything left of its first `=`.

    /// `nil` for blank lines, `SPOKEN:` lines and anything whose left side is not a bare identifier.
    public static func statementID(of line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let equals = trimmed.firstIndex(of: "=") else { return nil }
        let id = trimmed[trimmed.startIndex..<equals].trimmingCharacters(in: .whitespaces)
        guard let first = id.first, first.isLetter || first == "_",
              id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
        else { return nil }
        return id
    }

    /// In line order; duplicates are reported as they appear.
    public static func statementIDs(in document: String) -> [String] {
        document.split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { statementID(of: String($0)) }
    }

    /// Every identifier the right-hand sides name, in child lists or as bare positional arguments; never callees or strings.
    public static func referencedIDs(in document: String) -> Set<String> {
        var referenced: Set<String> = []
        for raw in document.split(separator: "\n", omittingEmptySubsequences: false) {
            referenced.formUnion(references(inLine: String(raw)))
        }
        return referenced
    }

    /// Ordered, for `changedStatementIDs`.
    private static func references(inLine line: String) -> [String] {
        guard let equals = line.firstIndex(of: "=") else { return [] }
        var referenced: [String] = []
        var token = ""
        /// `calling`: the token was ended by `(`, so it is the callee.
        func end(calling: Bool = false) {
            defer { token = "" }
            guard !calling, let first = token.first, first.isLetter || first == "_",
                  token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                  !Self.literalWords.contains(token)
            else { return }
            referenced.append(token)
        }
        for character in withoutStringLiterals(String(line[line.index(after: equals)...])) {
            switch character {
            case "(": end(calling: true)
            case "[", "]", ")", ",", " ", "\t": end()
            default: token.append(character)
            }
        }
        end()
        return referenced
    }

    /// Blocks `next` adds or rewrites relative to `previous`, ignoring whitespace outside strings. Added first, then rewritten.
    public static func changedStatementIDs(from previous: String, to next: String) -> [String] {
        func lines(_ document: String) -> [String: String] {
            var byID: [String: String] = [:]
            for raw in document.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(raw)
                if let id = statementID(of: line), byID[id] == nil { byID[id] = line }
            }
            return byID
        }
        let before = lines(previous)
        let after = lines(next)
        let added = Set(after.keys.filter { $0 != "root" && before[$0] == nil })
        let rewritten = Set(after.compactMap { id, line -> String? in
            guard id != "root", let old = before[id] else { return nil }
            return withoutLooseWhitespace(old) != withoutLooseWhitespace(line) ? id : nil
        })
        guard !added.isEmpty || !rewritten.isEmpty else { return [] }

        let order = readingOrder(lines: after, statementIDs: statementIDs(in: next))
        return order.filter { added.contains($0) } + order.filter { rewritten.contains($0) }
    }

    /// `root` first, then each statement as a walk from `root` reaches it, then unreached ones in line order.
    public static func readingOrder(_ document: String) -> [String] {
        var lines: [String: String] = [:]
        for raw in document.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if let id = statementID(of: line), lines[id] == nil { lines[id] = line }
        }
        return readingOrder(lines: lines, statementIDs: statementIDs(in: document))
    }

    private static func readingOrder(lines: [String: String], statementIDs: [String]) -> [String] {
        var order: [String] = []
        var visited: Set<String> = []
        func walk(_ id: String) {
            guard visited.insert(id).inserted, let line = lines[id] else { return }
            order.append(id)
            for child in references(inLine: line) { walk(child) }
        }
        walk("root")
        for id in statementIDs where !visited.contains(id) { walk(id) }
        return order
    }

    /// Removes whitespace outside string literals, escapes honoured.
    private static func withoutLooseWhitespace(_ line: String) -> String {
        var out = ""
        var inside = false
        var escaped = false
        for character in line {
            if escaped {
                escaped = false
            } else if character == "\\" {
                if inside { escaped = true }
            } else if character == "\"" {
                inside.toggle()
            } else if !inside, character.isWhitespace {
                continue
            }
            out.append(character)
        }
        return out
    }

    private static let literalWords: Set<String> = ["true", "false", "null"]

    /// Removes every `"…"` span, escapes honoured; quoted text can hold brackets and commas.
    private static func withoutStringLiterals(_ line: String) -> String {
        var out = ""
        var inside = false
        var escaped = false
        for character in line {
            if escaped {
                escaped = false
            } else if character == "\\" {
                if inside { escaped = true } else { out.append(character) }
            } else if character == "\"" {
                inside.toggle()
            } else if !inside {
                out.append(character)
            }
        }
        return out
    }
}
