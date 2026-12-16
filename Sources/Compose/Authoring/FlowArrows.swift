import Foundation

/// Finds `Flow` arrows whose ends name a box their own `Flow` does not list.
enum FlowArrows {
    /// One line per bad arrow: `proposedPath: personToInterruptAfter starts at "person"`.
    static func dangling(in document: String) -> [String] {
        var statements: [String: String] = [:]
        var flows: [String] = []
        for line in document.components(separatedBy: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if statements[name] == nil, call("Flow", value) != nil { flows.append(name) }
            statements[name] = value
        }
        var found: [String] = []
        for flow in flows {
            guard let args = statements[flow].flatMap({ call("Flow", $0) }), args.count >= 2 else { continue }
            let boxes = Set(items(args[0], statements).compactMap { strings(call("FlowNode", $0.text))?.first })
            for edge in items(args[1], statements) {
                guard let ends = strings(call("FlowEdge", edge.text)), ends.count >= 2 else { continue }
                let label = edge.name ?? "an arrow"
                if !boxes.contains(ends[0]) { found.append("\(flow): \(label) starts at \"\(ends[0])\"") }
                if !boxes.contains(ends[1]) { found.append("\(flow): \(label) ends at \"\(ends[1])\"") }
            }
        }
        return found
    }

    /// The list's items as call text, following names to their statements.
    private static func items(_ text: String, _ statements: [String: String], depth: Int = 0)
        -> [(name: String?, text: String)] {
        guard depth < 4 else { return [] }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            return split(String(trimmed.dropFirst().dropLast())).flatMap { item -> [(name: String?, text: String)] in
                guard let value = statements[item] else { return [(nil, item)] }
                return value.hasPrefix("[") ? items(value, statements, depth: depth + 1) : [(item, value)]
            }
        }
        guard let value = statements[trimmed] else { return [] }
        return items(value, statements, depth: depth + 1)
    }

    /// The top-level arguments of `name(...)`, or nil when `text` is not that call.
    private static func call(_ name: String, _ text: String) -> [String]? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(name + "("), trimmed.hasSuffix(")") else { return nil }
        return split(String(trimmed.dropFirst(name.count + 1).dropLast()))
    }

    /// The leading string-literal arguments.
    private static func strings(_ args: [String]?) -> [String]? {
        args.map { $0.prefix { $0.hasPrefix("\"") }.compactMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) } }
    }

    /// Splits on commas outside quotes and brackets.
    private static func split(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quoted = false
        var escaped = false
        for character in text {
            if quoted {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { quoted = false }
            } else if character == "\"" {
                quoted = true
            } else if "([{".contains(character) {
                depth += 1
            } else if ")]}".contains(character) {
                depth -= 1
            } else if character == ",", depth == 0 {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                continue
            }
            current.append(character)
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { parts.append(last) }
        return parts
    }
}
