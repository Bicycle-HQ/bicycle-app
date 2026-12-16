import Foundation
import Base
import KnowledgeBase

extension Decide {

    /// The final may add at most this many content words to the partial.
    public static let maxAddedContentWords = 2

    /// The final adds at most two content words and drops none. The partial's last word may be cut mid-word, so it matches any final word it begins.
    public static func acceptsPausePlan(partial: String, final: String) -> Bool {
        let difference = wordDifference(partial: partial, final: final)
        return difference.dropped.isEmpty && difference.added.count <= maxAddedContentWords
    }

    struct WordDifference {
        let added: [String]
        let dropped: [String]
    }

    /// Filler removed, spoken order, repeats dropped.
    static func orderedContentWords(_ text: String) -> [String] {
        var seen = Set<String>()
        var words: [String] = []
        for token in text.split(whereSeparator: \.isWhitespace) {
            for word in BoardRetrievalPrefetch.contentWords(String(token)).sorted() where seen.insert(word).inserted {
                words.append(word)
            }
        }
        return words
    }

    static func wordDifference(partial: String, final: String) -> WordDifference {
        let early = orderedContentWords(partial)
        var unmatched = orderedContentWords(final)
        var dropped: [String] = []
        for (index, word) in early.enumerated() {
            if let match = unmatched.firstIndex(of: word) {
                unmatched.remove(at: match)
                continue
            }
            if index == early.count - 1, let match = unmatched.firstIndex(where: { $0.hasPrefix(word) }) {
                unmatched.remove(at: match)
                continue
            }
            dropped.append(word)
        }
        return WordDifference(added: unmatched, dropped: dropped)
    }
}
