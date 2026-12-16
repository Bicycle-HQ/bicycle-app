import Foundation
import Base

// A follow-up chip's click arrives as bare question text; only an explicit `Button` carries `why:<id>`.
public enum FollowUpRouter {

    public struct Decision: Equatable, Sendable {
        public let question: String
        public let anchorBlock: String?
        public let signal: ComprehensionSignal

        public init(question: String, anchorBlock: String?, signal: ComprehensionSignal) {
            self.question = question
            self.anchorBlock = anchorBlock
            self.signal = signal
        }
    }

    /// Shared with `AuthoringRunner.houseRules` rule 6 so writer and reader cannot drift.
    public static let whyPrefix = "why:"

    /// Both spellings: the page posts the runtime's `"continue_conversation"` while the document names `@ToAssistant`.
    public static let continuationActionTypes = ["continue_conversation", "toassistant"]

    // MARK: - The decision

    /// `nil` means "traced and dropped", never "guessed at".
    public static func decide(action: IslandAction, parentDocument: String) -> Decision? {
        guard continuationActionTypes.contains(action.actionType.lowercased()) else { return nil }

        let message = action.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return nil }

        guard message.hasPrefix(whyPrefix) else {
            // A chip is a choice from the offered options; no `because` is asked for.
            return Decision(question: message, anchorBlock: nil,
                            signal: .chose(option: message, because: nil))
        }

        let id = String(message.dropFirst(whyPrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // `why:` with no id is malformed; inventing a question would hide that.
        guard !id.isEmpty else { return nil }

        return Decision(question: whyQuestion(for: id, in: parentDocument), anchorBlock: id,
                        signal: .askedAbout(location: "block:\(id)"))
    }

    // MARK: - Reading the parent document

    /// The `why:<id>` button's label, else the section title (older documents), else the bare id.
    static func whyQuestion(for id: String, in document: String) -> String {
        if let label = whyButtonLabel(for: id, in: document) { return label }
        return "Why \(sectionTitle(for: id, in: document) ?? id)?"
    }

    /// Skips the old stock `"Why?"` label, which names nothing.
    private static func whyButtonLabel(for id: String, in document: String) -> String? {
        let wire = whyPrefix + id
        for line in document.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard callName(of: trimmed) == "Button" else { continue }
            let literals = stringLiterals(in: trimmed)
            guard literals.contains(wire), let label = literals.first else { continue }
            let stripped = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard stripped.lowercased() != "why?", stripped.lowercased() != "why" else { return nil }
            return stripped.isEmpty ? nil : stripped
        }
        return nil
    }

    /// Takes the last of the first two literals, so both `SectionItem(id, title, …)` and `SectionItem(title, …)` read correctly.
    public static func sectionTitle(for id: String, in document: String) -> String? {
        guard let line = statementLine(named: id, in: document),
              callName(of: line) == "SectionItem" else { return nil }
        let literals = stringLiterals(in: line)
        guard !literals.isEmpty else { return nil }
        return literals.count >= 2 ? literals[1] : literals[0]
    }

    /// Includes the child statements, where the body text lives. Returned as source lines for the author's `anchorText`.
    public static func blockText(for id: String, in document: String) -> String? {
        guard let line = statementLine(named: id, in: document) else { return nil }
        let children = identifierList(in: line)
        let childLines = children.compactMap { statementLine(named: $0, in: document) }
        return ([line] + childLines).joined(separator: "\n")
    }

    // MARK: - A very small openui-lang reader

    // Line-based, not a parser: the format is one statement per physical line, and a parser would be a second definition.

    private static func statementLine(named name: String, in document: String) -> String? {
        document.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { line in
                guard let equals = line.firstIndex(of: "=") else { return false }
                return line[line.startIndex..<equals].trimmingCharacters(in: .whitespaces) == name
            }
    }

    /// `SectionItem` out of `s2 = SectionItem("s2", "Forking", [b])`.
    public static func callName(of line: String) -> String? {
        guard let equals = line.firstIndex(of: "="),
              let open = line[line.index(after: equals)...].firstIndex(of: "(") else { return nil }
        return line[line.index(after: equals)..<open].trimmingCharacters(in: .whitespaces)
    }

    /// JS-string-literal escaping: `\"`, `\n`, `\\`.
    public static func stringLiterals(in line: String) -> [String] {
        var literals: [String] = []
        var current = ""
        var inside = false
        var escaped = false
        for character in line {
            if escaped {
                switch character {
                case "n": current.append("\n")
                case "t": current.append("\t")
                default: current.append(character)
                }
                escaped = false
            } else if character == "\\" {
                if inside { escaped = true }
            } else if character == "\"" {
                if inside { literals.append(current); current = "" }
                inside.toggle()
            } else if inside {
                current.append(character)
            }
        }
        return literals
    }

    /// Walks the same escape state as `stringLiterals`, since nothing inside a literal is an identifier.
    private static func identifierList(in line: String) -> [String] {
        var names: [String] = []
        var current = ""
        var inside = false
        var escaped = false
        var depth = 0
        for character in line {
            if escaped { escaped = false; continue }
            if inside {
                if character == "\\" { escaped = true } else if character == "\"" { inside = false }
                continue
            }
            switch character {
            case "\"": inside = true
            case "[": depth += 1
            case "]", ",":
                if depth > 0 {
                    let name = current.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty, name.first?.isNumber != true { names.append(name) }
                }
                current = ""
                if character == "]" { depth = max(0, depth - 1) }
            default:
                if depth > 0 { current.append(character) }
            }
        }
        return names
    }
}
