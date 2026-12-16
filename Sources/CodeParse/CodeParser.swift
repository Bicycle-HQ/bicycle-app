import Foundation
import Synchronization
import SwiftTreeSitter

public struct CodeDefinition: Sendable, Equatable {
    public let name: String
    public let kind: String
    /// 1-based.
    public let line: Int
    /// 1-based.
    public let endLine: Int
    /// Or the receiver named in the source; nil at top level.
    public let container: String?
    /// UTF-16.
    public let start: Int
    public let end: Int

    /// An extension or impl declares nothing of its own: its name is the extended type's.
    public var isTarget: Bool { kind != "extension" && kind != "impl" }
}

public struct CodeReference: Sendable, Equatable {
    public let name: String
    public let kind: String
    /// 1-based.
    public let line: Int
    /// Index into `definitions` of the innermost enclosing declaration.
    public let source: Int?
    /// `Trace` in `Trace.line(…)`, `self` in `self.run()`; nil unless a bare name.
    public let qualifier: String?
}

public struct ParsedCode: Sendable {
    public let grammar: CodeGrammar
    public let definitions: [CodeDefinition]
    public let references: [CodeReference]
    public let hasErrors: Bool
}

/// Thread-safe: each call makes its own parser; compiled queries are shared. No tree is kept.
public enum CodeParser {
    private static let queries = Mutex<[CodeGrammar: Query]>([:])
    private static let failures = Mutex<[CodeGrammar: String]>([:])

    static func query(_ grammar: CodeGrammar) -> Query? {
        if let cached = queries.withLock({ $0[grammar] }) { return cached }
        do {
            let compiled = try Query(language: grammar.language, data: Data(CodeQueries.source(grammar).utf8))
            queries.withLock { $0[grammar] = compiled }
            return compiled
        } catch {
            failures.withLock { $0[grammar] = "\(error)" }
            return nil
        }
    }

    /// A store built with other queries is stale.
    public static var queriesText: String {
        CodeGrammar.allCases.map { "\($0.rawValue)\n\(CodeQueries.source($0))" }.joined(separator: "\n")
    }

    public static func queryError(_ grammar: CodeGrammar) -> String? {
        _ = query(grammar)
        return failures.withLock { $0[grammar] }
    }

    public static func parse(_ text: String, grammar: CodeGrammar) -> ParsedCode? {
        guard let query = query(grammar) else { return nil }
        let parser = Parser()
        guard (try? parser.setLanguage(grammar.language)) != nil, let tree = parser.parse(text),
              let root = tree.rootNode else { return nil }
        let ns = text as NSString
        let context = Predicate.Context(string: text)
        func textOf(_ node: Node) -> String {
            let range = node.range
            guard range.location != NSNotFound, NSMaxRange(range) <= ns.length else { return "" }
            return ns.substring(with: range)
        }
        let lines = text.components(separatedBy: "\n")

        var definitions: [CodeDefinition] = []
        var explicitContainers: [Int: String] = [:]
        var seen: [String: Int] = [:]
        struct RawReference { let name: String; let kind: String; let line: Int; let offset: Int; let qualifier: String? }
        var raw: [RawReference] = []

        let cursor = query.execute(in: tree)
        while let match = cursor.next() {
            guard match.allowed(in: context) else { continue }
            var tag: (role: String, kind: String, node: Node)?
            var nameNode: Node?
            var containerNode: Node?
            var requireText: String?
            for capture in match.captures {
                guard let captureName = capture.name else { continue }
                if captureName == "name" { nameNode = capture.node }
                else if captureName == "container" { containerNode = capture.node }
                else if captureName == "_require" { requireText = textOf(capture.node) }
                else if captureName.hasPrefix("definition.") {
                    tag = ("definition", String(captureName.dropFirst("definition.".count)), capture.node)
                } else if captureName.hasPrefix("reference.") {
                    tag = ("reference", String(captureName.dropFirst("reference.".count)), capture.node)
                }
            }
            guard let tag, let nameNode else { continue }
            let line = Int(nameNode.pointRange.lowerBound.row) + 1
            if tag.role == "definition" {
                var kind = tag.kind
                let name = simpleName(textOf(nameNode))
                guard !name.isEmpty else { continue }
                // Parity with the regex extractor: only static Swift properties and Python constants.
                if kind == "property" {
                    let declaration = line <= lines.count ? lines[line - 1] : ""
                    guard declaration.contains("static let ") || declaration.contains("static var ") else { continue }
                    kind = "constant"
                }
                if grammar == .python, kind == "constant", name.range(of: #"^[A-Z][A-Z0-9_]*$"#, options: .regularExpression) == nil {
                    continue
                }
                let key = "\(name)@\(line)"
                if let existing = seen[key] {
                    // `const f = () => …` matches twice: keep the more specific kind.
                    if definitions[existing].kind == "constant", kind != "constant" {
                        definitions[existing] = CodeDefinition(name: name, kind: kind, line: line,
                                                               endLine: definitions[existing].endLine,
                                                               container: nil, start: definitions[existing].start,
                                                               end: definitions[existing].end)
                    }
                    continue
                }
                let range = tag.node.range
                seen[key] = definitions.count
                if let containerNode { explicitContainers[definitions.count] = simpleName(textOf(containerNode)) }
                definitions.append(CodeDefinition(name: name, kind: kind, line: line,
                                                  endLine: Int(tag.node.pointRange.upperBound.row) + 1,
                                                  container: nil, start: range.location,
                                                  end: range.location + range.length))
            } else {
                var name = textOf(nameNode)
                if tag.kind == "import" {
                    name = importName(name, grammar: grammar)
                    if requireText == "require_relative", !name.hasPrefix(".") { name = "./" + name }
                } else {
                    name = simpleName(name)
                    // Swift parses a subscript, `edge["from"]`, as a call.
                    if tag.kind == "call", grammar == .swift || grammar == .kotlin {
                        let after = NSMaxRange(nameNode.range)
                        if after < ns.length, ns.character(at: after) == 0x5B { continue }
                    }
                }
                guard !name.isEmpty else { continue }
                let qualifier = tag.kind == "call" ? receiver(of: nameNode, textOf: textOf) : nil
                raw.append(RawReference(name: name, kind: tag.kind, line: line, offset: nameNode.range.location,
                                        qualifier: qualifier))
            }
        }
        let hasErrors = root.hasError

        let containerKinds: Set<String> = ["class", "interface", "module", "extension", "impl", "type"]
        let resolved = definitions.enumerated().map { index, definition -> CodeDefinition in
            var container = explicitContainers[index]
            if container == nil {
                var best: CodeDefinition?
                for other in definitions where containerKinds.contains(other.kind)
                    && other.start <= definition.start && definition.end <= other.end
                    && !(other.start == definition.start && other.end == definition.end) {
                    if best.map({ other.end - other.start < $0.end - $0.start }) ?? true { best = other }
                }
                container = best?.name
            }
            return CodeDefinition(name: definition.name, kind: definition.kind, line: definition.line,
                                  endLine: definition.endLine, container: container,
                                  start: definition.start, end: definition.end)
        }
        let references = raw.map { reference -> CodeReference in
            var source: Int?
            for (index, definition) in resolved.enumerated()
            where definition.start <= reference.offset && reference.offset < definition.end {
                if source.map({ definition.end - definition.start < resolved[$0].end - resolved[$0].start }) ?? true {
                    source = index
                }
            }
            return CodeReference(name: reference.name, kind: reference.kind, line: reference.line, source: source,
                                 qualifier: reference.qualifier)
        }
        return ParsedCode(grammar: grammar, definitions: resolved, references: references, hasErrors: hasErrors)
    }

    static func receiver(of name: Node, textOf: (Node) -> String) -> String? {
        guard var member = name.parent else { return nil }
        if member.nodeType == "navigation_suffix", let up = member.parent { member = up }
        let memberTypes: Set<String> = ["navigation_expression", "member_expression", "attribute", "selector_expression",
                                         "field_expression", "scoped_identifier", "method_invocation",
                                         "qualified_identifier", "call"]
        guard let type = member.nodeType, memberTypes.contains(type), let first = member.namedChild(at: 0),
              first != name else { return nil }
        let text = textOf(first)
        guard text.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else { return nil }
        return text
    }

    /// `Foo<Bar>` → `Foo`; `A.B` and `a::b` → `B`, `b`.
    static func simpleName(_ text: String) -> String {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let angle = name.firstIndex(of: "<") { name = String(name[..<angle]) }
        if let range = name.range(of: "::", options: .backwards) { name = String(name[range.upperBound...]) }
        if let dot = name.lastIndex(of: ".") { name = String(name[name.index(after: dot)...]) }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func importName(_ text: String, grammar: CodeGrammar) -> String {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`<>"))
        if grammar == .rust {
            if let brace = name.firstIndex(of: "{") { name = String(name[..<brace]) }
            if let alias = name.range(of: " as ") { name = String(name[..<alias.lowerBound]) }
            while name.hasSuffix(":") { name.removeLast() }
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
