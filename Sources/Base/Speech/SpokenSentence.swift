import Foundation

/// Whether a partial transcript is finished, judged by its last word: endpointing fires on pauses, and a
/// turn ending on "and" or "would" is not over.
public enum SpokenSentence {
    /// Each word costs an extra EOU window on turns that really end with it, so only words that rarely end a sentence qualify.
    public static let connectives: Set<String> = [
        "and", "or", "but", "like", "so", "how", "would", "what", "to", "the", "that",
    ]

    /// A partial already ending in "." or "?" is finished whatever its last word.
    public static func endsOnAConnective(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        guard !".?!,;:".contains(last) else { return false }
        guard let word = trimmed.split(whereSeparator: { $0 == " " || $0 == "\n" }).last else { return false }
        return connectives.contains(word.lowercased())
    }
}
