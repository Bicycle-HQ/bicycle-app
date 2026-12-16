import Foundation

/// Pure rules for naming a board from how its conversation opened: which turns qualify, the prompt, and cleanup.
public enum BoardNaming {

    /// The prompt asks for five words; this caps a model that does not listen.
    public static let maxNameLength = 60

    /// Whole-message matches only, after trim/lowercase/punctuation strip, so a brief that opens politely still names.
    public static let greetingStoplist: Set<String> = [
        "hello", "hi", "hey", "thanks", "ok", "yes", "no", "testing",
    ]

    /// Six is the shortest real brief seen ("add a hello file containing the word hi"); shorter openings name the tool, not the work.
    public static let minimumWordsToName = 6

    public static func isSubstantiveTurn(_ text: String) -> Bool {
        let stripped = text.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        ).lowercased()
        guard !stripped.isEmpty, !greetingStoplist.contains(stripped) else { return false }
        return stripped.split(whereSeparator: \.isWhitespace).count >= minimumWordsToName
    }

    /// Names that describe the medium, not the work (e.g. "New Conversation").
    public static let genericNames: Set<String> = [
        "new conversation", "conversation", "chat", "untitled", "new board",
        "hello", "greeting",
    ]

    /// Two or fewer characters count as generic.
    public static func isGenericName(_ name: String) -> Bool {
        let stripped = name.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        ).lowercased()
        if stripped.count <= 2 { return true }
        return genericNames.contains(stripped)
    }

    /// Named from how the conversation opens; later turns describe where the work went.
    public static let maxUserTurns = 3
    public static let maxExcerptCharacters = 600

    public static func prompt(for turns: [ConversationMessage]) -> String {
        let excerpt = String(
            turns.filter { $0.role == .user }
                .prefix(maxUserTurns)
                .map(\.text)
                .joined(separator: "\n")
                .prefix(maxExcerptCharacters)
        )
        return """
        Below is how a spoken conversation between a person and a coding assistant began.

        Name what this conversation is about or what work was asked for, as a noun phrase of two to five words a person would recognise in a list of projects. Never a generic label like "New Conversation". No quotes, no trailing punctuation.

        Return a JSON object with one key, "name".

        <conversation>
        \(excerpt)
        </conversation>
        """
    }

    /// Fixes quotes, trailing punctuation and length instead of discarding the answer.
    public static func normalise(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Wrapping quotes only, once; a name may contain a quote.
        for pair in [("\"", "\""), ("'", "'"), ("\u{201C}", "\u{201D}")]
        where name.count > 1 && name.hasPrefix(pair.0) && name.hasSuffix(pair.1) {
            name = String(name.dropFirst().dropLast())
            break
        }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = name.last, ".,;:!".contains(last) { name.removeLast() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        guard name.count > maxNameLength else { return name }
        // Cut at a word boundary; the ellipsis is inside the budget.
        let body = name.prefix(maxNameLength - 1)
        let cut = body.lastIndex(of: " ").map { String(body[body.startIndex..<$0]) } ?? String(body)
        return cut.trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }

    /// Also inside a code fence or prose; `nil` when there is none.
    public static func name(fromJSONAnswer text: String) -> String? {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close,
              let data = String(text[open...close]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["name"] as? String, !name.isEmpty else { return nil }
        return name
    }
}
