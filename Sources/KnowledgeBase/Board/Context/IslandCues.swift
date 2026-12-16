import Base
import Foundation

extension CueTable {
    // MARK: - From an island's document

    /// `root`, the anchored block, the last amendment's blocks, then reading order, until
    /// `maxRows`. A tool-tag name (`invoke`, `parameter`) is never offered: the markup stripper
    /// would read it as a tag.
    public static func island(_ islandID: String, document: String, anchorBlockID: String? = nil,
                              patches: [String] = []) -> CueTable {
        var lines: [String: String] = [:]
        for raw in document.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if let id = OpenUILang.statementID(of: line), lines[id] == nil { lines[id] = line }
        }
        guard lines["root"] != nil else { return CueTable(rows: []) }
        let referenced = OpenUILang.referencedIDs(in: document)
        func offerable(_ id: String) -> Bool {
            lines[id] != nil && (id == "root" || referenced.contains(id)) && isOfferableKey(id)
                && !id.hasSuffix("Asked") && !id.hasSuffix("AskedItem") && !id.hasSuffix("AskedAnswer")
        }
        var keys: [String] = []
        let candidates = ["root"] + [anchorBlockID].compactMap { $0 } + patches + OpenUILang.readingOrder(document)
        for id in candidates where keys.count < maxRows && !keys.contains(id) && offerable(id) {
            keys.append(id)
        }
        return CueTable(rows: keys.map { key in
            Row(key: key, address: Address(surface: islandID, part: key == "root" ? nil : key),
                label: key == "root" ? "the whole island" : label(ofStatement: lines[key] ?? ""))
        })
    }

    /// Prefers the first literal with a space: a block's first argument is often a variant or its own id.
    public static func label(ofStatement line: String) -> String {
        guard let equals = line.firstIndex(of: "=") else { return "" }
        let right = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        let callee = String(right.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
        let literals = stringLiterals(in: right)
        guard let literal = literals.first(where: { $0.contains(" ") })
                ?? literals.first(where: { !variantWords.contains($0.lowercased()) }) ?? literals.first,
              !literal.isEmpty else { return callee }
        return callee + " \"" + cut(literal) + "\""
    }

    public static func stringLiterals(in text: String) -> [String] {
        var literals: [String] = []
        var current = ""
        var inside = false
        var escaped = false
        for character in text {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\", inside {
                escaped = true
            } else if character == "\"" {
                if inside { literals.append(current); current = "" }
                inside.toggle()
            } else if inside {
                current.append(character)
            }
        }
        return literals
    }

    public static func cut(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard flat.count > labelLimit else { return flat }
        let head = flat.prefix(labelLimit + 1)
        if let space = head.lastIndex(of: " ") {
            return String(head[..<space]).trimmingCharacters(in: .whitespaces)
        }
        return String(flat.prefix(labelLimit))
    }
}
