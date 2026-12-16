import Foundation

// A shared layer's contract from its `_layers/<id>.md` front matter: the parts its section must hold
// and what the voice says. Checked when the companion island lands; findings join the one repair.
// Checks are about shape, never a subject. Front matter:
//   parts: invariant=Prose:What stays true | formula=CodeBlock | symbols=Term | cost=Prose
//   voice: Say the invariant with the example's items, then the cost with its numbers.

public struct LayerContract: Equatable, Sendable {
    public struct Part: Equatable, Sendable {
        public var id: String
        public var component: String
        public var title: String?
        public init(id: String, component: String, title: String? = nil) {
            self.id = id
            self.component = component
            self.title = title
        }
    }

    public var id: String
    public var parts: [Part]
    public var voice: String?

    public init(id: String, parts: [Part], voice: String?) {
        self.id = id
        self.parts = parts
        self.voice = voice
    }

    /// `invariant=Prose:What stays true | formula=CodeBlock`.
    public static func parse(id: String, parts: String?, voice: String?) -> LayerContract {
        let list = (parts ?? "").split(separator: "|").compactMap { raw -> Part? in
            let pair = raw.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[0].isEmpty else { return nil }
            let rest = pair[1].split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return Part(id: pair[0], component: rest.first ?? "Prose", title: rest.count > 1 ? rest[1] : nil)
        }
        return LayerContract(id: id, parts: list, voice: voice?.trimmingCharacters(in: .whitespaces))
    }

    // MARK: Registry

    private static let lock = Lock()
    nonisolated(unsafe) private static var known: [String: LayerContract] = [:]

    public static func register(_ contract: LayerContract) {
        lock.withLock { known[contract.id] = contract }
    }

    public static func contract(_ id: String) -> LayerContract? {
        lock.withLock { known[id] }
    }

    // MARK: Check

    public struct Finding: Equatable, Sendable {
        public var part: String
        public var message: String
    }

    /// Each part's component (and title) appears; `symbols`: every 1–3 character CodeBlock identifier
    /// has a Term; `invariant` names an item or the readout; `cost` names item and step counts;
    /// `contrast` cites a what-if or the naive state.
    public func check(sectionText text: String, record: ExampleRecord?) -> (missing: [String], undefined: [String],
                                                                          findings: [Finding]) {
        var missing: [String] = []
        var findings: [Finding] = []
        let lower = text.lowercased()
        for part in parts {
            // "Equation/CodeBlock": any one of the components will do.
            let hasComponent = Self.alternatives(part.component).contains { text.contains($0 + "(") }
            let hasTitle = part.title.map { lower.contains($0.lowercased()) } ?? true
            if !hasComponent || !hasTitle {
                missing.append(part.id)
                findings.append(Finding(part: part.id, message: "The #\(id) section has no "
                    + Self.alternatives(part.component).joined(separator: " or ")
                    + (part.title.map { " titled \"\($0)\"" } ?? "") + " for its \(part.id) part."))
                continue
            }
            guard let record else { continue }
            switch part.id {
            case "invariant":
                let names = record.items.map { $0.label.lowercased() } + [record.readout?.lowercased()].compactMap { $0 }
                if !names.contains(where: { !$0.isEmpty && lower.contains($0) }) {
                    findings.append(Finding(part: part.id, message: "The \(part.id) part names no item of the example"
                        + (record.readout.map { " and not its \($0)" } ?? "") + "; say what stays true about its items."))
                }
            case "cost":
                let n = record.kind == .exchange ? record.messages.count : record.items.count
                if !text.contains("\(n)") || !text.contains("\(record.steps.count)") {
                    findings.append(Finding(part: part.id, message: "The cost part must use this example's size: "
                        + "\(n) items and \(record.steps.count) steps, then say how the count grows."))
                }
            case "contrast":
                let cites = record.alternatives.contains { alt in
                    !ExampleRecord.contentWords(alt.asks + " " + alt.change)
                        .intersection(ExampleRecord.contentWords(text)).isEmpty
                } || lower.contains("without")
                if !cites {
                    findings.append(Finding(part: part.id, message: "The contrast part must cite one of the example's "
                        + "what-ifs or what the places would hold without the property."))
                }
            default:
                break
            }
        }
        // A CodeBlock of sentences is not a formula.
        if parts.contains(where: { $0.id == "formula" }), !missing.contains("formula"),
           Self.codeIsProse(Self.codeBlocks(text)) {
            missing.append("formula")
            findings.append(Finding(part: "formula", message: "The #\(id) section's CodeBlock holds sentences, "
                + "not a formula or pseudocode; write the rule in symbols."))
        }
        let undefined = parts.contains { $0.id == "symbols" } ? Self.undefinedSymbols(text, record: record) : []
        if !undefined.isEmpty {
            findings.append(Finding(part: "symbols", message: "These names in the code are not defined by a Term: "
                + undefined.joined(separator: ", ") + ". Add one Term per name."))
        }
        return (missing, undefined, findings)
    }

    public static func partAsk(id: String, component: String, title: String?) -> String {
        let head = "write one \(alternatives(component).joined(separator: " or "))" + (title.map { " titled \"\($0)\"" } ?? "")
        if id == "formula", alternatives(component).contains("Equation") {
            return head + ": a formula as one Equation (its LaTeX, each symbol named, one plain sentence saying what it"
                + " means), or short pseudocode in symbols as one CodeBlock; never sentences"
        }
        switch id {
        case "invariant":
            return head + ": what stays true after every step, in general terms for any input, then shown with the "
                + "example's items"
        case "formula":
            return head + ": the rule as a formula or short pseudocode in symbols, never sentences"
        case "symbols":
            return head + " for each symbol of one to three characters the formula uses, in plain words"
        case "cost":
            return head + ": the cost with this example's item count and step count, then as a function of the "
                + "input's size (big-O), each letter named"
        default:
            return head + " for the \(id) part"
        }
    }

    /// `"Equation/CodeBlock"` → `["Equation", "CodeBlock"]`.
    static func alternatives(_ component: String) -> [String] {
        let list = component.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return list.isEmpty ? [component] : list
    }

    /// Language argument and quotes removed.
    static func codeBlocks(_ text: String) -> String {
        var code = ""
        for line in text.split(separator: "\n") {
            guard let start = line.range(of: "CodeBlock(") else { continue }
            let args = String(line[start.upperBound...])
            // The last string literal of the call is the code.
            var literals: [String] = []
            var current = ""
            var inString = false
            var escaped = false
            for ch in args {
                if inString {
                    if escaped { current.append(ch); escaped = false; continue }
                    if ch == "\\" { current.append(ch); escaped = true; continue }
                    if ch == "\"" { literals.append(current); current = ""; inString = false; continue }
                    current.append(ch)
                } else if ch == "\"" {
                    inString = true
                } else if ch == ")" {
                    break
                }
            }
            guard let body = literals.last else { continue }
            code += body.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: " ")
                .replacingOccurrences(of: "\\\"", with: "\"") + "\n"
        }
        return code
    }

    /// Most non-empty lines are four or more words with no operator, bracket, call or assignment.
    static func codeIsProse(_ code: String) -> Bool {
        let lines = code.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        let operators = CharacterSet(charactersIn: "=<>+-*/()[]{}←→≤≥∑:%")
        let prose = lines.filter { line in
            line.split(separator: " ").count >= 4 && line.unicodeScalars.filter { operators.contains($0) }.count <= 1
        }
        return prose.count * 2 > lines.count
    }

    /// Only the code argument is read, without comments and strings; the record's labels, ids and
    /// readout count as defined; a block of sentences has no symbols.
    static func undefinedSymbols(_ text: String, record: ExampleRecord? = nil) -> [String] {
        let keywords: Set<String> = ["if", "in", "for", "and", "or", "not", "def", "let", "var", "end", "do", "to",
                                     "is", "of", "fn", "int", "len", "max", "min", "sum", "abs", "set", "get", "new",
                                     "nil", "try", "use", "pop", "add", "put", "all", "any", "map", "elif", "else",
                                     "o", "log", "str", "inf", "out", "it", "the", "a", "an", "by", "at", "on", "as",
                                     "while", "return", "true", "false", "none", "null", "key", "row"]
        var terms = Set<String>()
        for line in text.split(separator: "\n") {
            if let range = line.range(of: #"Term\(\s*"([^"]+)""#, options: .regularExpression) {
                let name = line[range].split(separator: "\"").dropFirst().first.map(String.init) ?? ""
                terms.insert(name.lowercased())
            }
        }
        if let record {
            for item in record.items { terms.insert(item.label.lowercased()); terms.insert(item.id.lowercased()) }
            for place in record.places { terms.insert(place.id.lowercased()); terms.insert(place.label.lowercased()) }
            if let readout = record.readout { terms.insert(readout.lowercased()) }
        }
        let raw = codeBlocks(text)
        if codeIsProse(raw) { return [] }
        let code = raw.split(separator: "\n").map { line -> String in
            var line = String(line)
            for marker in ["#", "//", "--"] {
                if let range = line.range(of: marker) { line = String(line[..<range.lowerBound]) }
            }
            return line.replacingOccurrences(of: #""[^"]*"|'[^']*'"#, with: " ", options: .regularExpression)
        }.joined(separator: "\n")
        var out: [String] = []
        for word in ExampleRecord.words(in: code).map(\.text) where (1...3).contains(word.count)
            && word.first?.isLetter == true && !keywords.contains(word.lowercased())
            && !terms.contains(word.lowercased()) && !out.contains(word) {
            out.append(word)
        }
        return out
    }
}
