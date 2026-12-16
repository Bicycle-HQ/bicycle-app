import Base
import Foundation

/// A lexical stand-in for a topic question. An utterance opens a new topic only with
/// `minimumNewWords` content words absent from the topic, recent messages and board labels.
public struct ConversationTopic: Sendable, Equatable {

    public private(set) var label: String?
    public private(set) var words: Set<String> = []

    public static let minimumNewWords = 4

    public init() {}

    /// The first topic is adopted without counting as a change, so edits before the first turn are kept.
    @discardableResult
    public mutating func observe(_ utterance: String, recent: [ConversationMessage] = [],
                                 boardLabels: [String] = []) -> Bool {
        let content = Self.contentWords(utterance)
        guard !content.isEmpty else { return false }
        guard label != nil else {
            label = Self.trimmed(utterance)
            words = content
            return false
        }
        var known = words
        for message in recent.suffix(2) { known.formUnion(Self.contentWords(message.text)) }
        for boardLabel in boardLabels { known.formUnion(Self.contentWords(boardLabel)) }
        if content.count >= Self.minimumNewWords, content.isDisjoint(with: known) {
            label = Self.trimmed(utterance)
            words = content
            return true
        }
        words.formUnion(content)
        return false
    }

    /// Three letters or more, trailing plural "s" dropped, stop words left out.
    public static func contentWords(_ text: String) -> Set<String> {
        var result: Set<String> = []
        for raw in text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }) {
            var word = String(raw).replacingOccurrences(of: "'", with: "")
            guard word.count >= 3, !stopWords.contains(word) else { continue }
            if word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss") { word.removeLast() }
            result.insert(word)
        }
        return result
    }

    static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let stopWords: Set<String> = [
        "the", "and", "for", "are", "but", "not", "you", "your", "yours", "our", "ours", "they", "them",
        "their", "this", "that", "these", "those", "there", "here", "what", "which", "who", "whom", "whose",
        "when", "where", "why", "how", "with", "without", "about", "from", "into", "onto", "over", "under",
        "then", "than", "just", "like", "want", "wants", "make", "made", "let", "lets", "its", "has", "have",
        "had", "was", "were", "been", "being", "will", "would", "could", "should", "can", "cant", "dont",
        "does", "did", "doing", "done", "any", "all", "some", "one", "two", "also", "very", "really", "okay",
        "yes", "yeah", "sure", "please", "thanks", "thank", "now", "think", "know", "see", "look", "tell",
        "say", "said", "get", "got", "going", "thing", "things", "something", "anything", "much", "many",
        "more", "most", "other", "another", "same", "again", "still", "only", "even", "well", "right",
        "need", "needs", "use", "used", "using", "way", "out", "off", "too", "after", "before", "next",
        "instead", "im", "ive", "youre", "thats", "whats", "hes", "shes", "isnt", "arent", "wasnt",
    ]
}
