import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Follow-up questions on an island. The author's own are stripped (it invented them when the material had none); one separate call lists them after the island lands.
public enum AuthoringFollowUps {
    /// The identifier of the block Canvas adds.
    public static let blockID = "followUps"

    public static let instruction = PromptSource.local(.islandFollowUps, """
        You read one island Bicycle has just shown a person, the question it answers, and what came before.
        List up to 3 deep-dive questions this person is most likely to ask next about parts of this island, each in their own words as a request. If none would help, return none.
        Each question must be about something the island actually shows. Do not repeat what the island already answers. Hints, when given, are questions the research agent suggested; use one only when it fits.
        Write each question for a newcomer: one idea, plain words, 12 words or fewer. Never join two questions with "and". Use no term the island does not explain. At most one question names a section number. Good: "Why is a rotation enough?", "What breaks if the two views differ?".
        Answer with JSON only, no prose and no code fences: {"questions": ["...", "..."]}. For none: {"questions": []}.
        """)

    public static func userPrompt(document: String, question: String, conversation: [String],
                                  knowledge: String?, hints: [String]) -> String {
        var sections = ["Question the island answers: \(question.isEmpty ? "none given" : question)",
                        "The island:\n\(document)"]
        if !conversation.isEmpty {
            sections.append("Recent conversation:\n" + conversation.joined(separator: "\n"))
        }
        if let knowledge = knowledge?.trimmingCharacters(in: .whitespacesAndNewlines), !knowledge.isEmpty {
            sections.append("What Bicycle knows about this board:\n" + String(knowledge.prefix(6_000)))
        }
        let hints = hints.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !hints.isEmpty {
            sections.append("Hints:\n" + hints.map { "- \($0)" }.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }

    /// Accepts `{"questions": [...]}` or a bare array, code fences allowed. At most three, trimmed, no repeats.
    public static func parse(_ text: String) -> [String] {
        let body = AuthoringRunner.strippingCodeFence(text)
        let raw: [Any]?
        if let start = body.firstIndex(of: "{"), let end = body.lastIndex(of: "}"), start < end,
           let data = String(body[start...end]).data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            raw = object["questions"] as? [Any]
        } else if let start = body.firstIndex(of: "["), let end = body.lastIndex(of: "]"), start < end,
                  let data = String(body[start...end]).data(using: .utf8) {
            raw = try? JSONSerialization.jsonObject(with: data) as? [Any]
        } else {
            raw = nil
        }
        var seen = Set<String>()
        return (raw ?? []).compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            .prefix(3).map { $0 }
    }

    public static func questions(in document: String) -> [String] {
        document.components(separatedBy: "\n").compactMap { line in
            guard let equals = line.firstIndex(of: "=") else { return nil }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("FollowUpItem(\""), let close = value.lastIndex(of: "\""),
                  close > value.index(value.startIndex, offsetBy: 13) else { return nil }
            let body = value[value.index(value.startIndex, offsetBy: 14)..<close]
            return body.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
    }

    /// Statements in `keeping` stay: an amendment must not lose the block Canvas added.
    public static func stripping(_ document: String, keeping: Set<String> = []) -> String {
        var lines = document.components(separatedBy: "\n")
        var removed: [String] = []
        lines.removeAll { line in
            guard let id = OpenUILang.statementID(of: line), !keeping.contains(id),
                  let equals = line.firstIndex(of: "=") else { return false }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("FollowUpBlock(") || value.hasPrefix("FollowUpItem(") else { return false }
            removed.append(id)
            return true
        }
        guard !removed.isEmpty else { return document }
        return stripping(lines.joined(separator: "\n"), removingNames: Set(removed))
    }

    static func stripping(_ document: String, removingNames names: Set<String>) -> String {
        guard !names.isEmpty else { return document }
        return document.components(separatedBy: "\n")
            .map { line in names.sorted().reduce(line) { removingReference(to: $1, in: $0) } }
            .joined(separator: "\n")
    }

    /// Last in `root`'s child list. Unchanged with no questions or no root line.
    public static func appending(_ questions: [String], to document: String) -> String {
        guard !questions.isEmpty else { return document }
        var lines = document.components(separatedBy: "\n")
        guard let root = lines.firstIndex(where: { OpenUILang.statementID(of: $0) == "root" }),
              let close = lines[root].lastIndex(of: "]") else { return document }
        let taken = Set(OpenUILang.statementIDs(in: document))
        func fresh(_ base: String) -> String {
            var id = base
            var n = 2
            while taken.contains(id) { id = "\(base)\(n)"; n += 1 }
            return id
        }
        let block = fresh(blockID)
        let items = questions.indices.map { fresh("followUp\($0 + 1)") }
        let before = String(lines[root][..<close])
        let separator = before.trimmingCharacters(in: .whitespaces).hasSuffix("[") ? "" : ", "
        lines[root] = before + separator + block + String(lines[root][close...])
        lines.append("\(block) = FollowUpBlock([\(items.joined(separator: ", "))])")
        for (id, question) in zip(items, questions) {
            let escaped = question.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: " ")
            lines.append("\(id) = FollowUpItem(\"\(escaped)\")")
        }
        return lines.joined(separator: "\n")
    }

    private static func removingReference(to id: String, in line: String) -> String {
        guard OpenUILang.statementID(of: line) != id else { return line }
        let name = NSRegularExpression.escapedPattern(for: id)
        var out = line
        for (pattern, template) in [
            (#"\s*,\s*\#(name)(?=\s*[\],])"#, ""),
            (#"(?<=\[)\s*\#(name)\s*,\s*"#, ""),
            (#"\[\s*\#(name)\s*\]"#, "[]"),
        ] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            out = regex.stringByReplacingMatches(
                in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        return out
    }
}

extension AuthoringRunner {
    /// Drops a closing question, which would come back as a follow-up item. A reply that is only a question is kept.
    public static func droppingClosingQuestion(_ reply: String) -> String {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasSuffix("?") else { return text }
        let body = text.dropLast()
        var cut: String.Index?
        var index = body.startIndex
        while index < body.endIndex {
            let next = body.index(after: index)
            if ".!?\n".contains(body[index]), next == body.endIndex || body[next].isWhitespace {
                cut = next
            }
            index = next
        }
        guard let cut else { return text }
        let kept = String(body[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? text : kept
    }
}
