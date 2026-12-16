import Foundation
import Base

public extension TaskEvent {

    static func strippingSubject(_ brief: String) -> String {
        guard let range = brief.range(of: " (Subject: ", options: .backwards), brief.hasSuffix(")") else {
            return brief
        }
        return String(brief[..<range.lowerBound])
    }

    /// "make it shorter" refers back; "can you check why it crashes on launch" does not.
    static let shortReferBackWords = 6
    /// A plural back-reference names a set already on the table ("explain each of them file by file").
    static let pluralReferBackWords = 12

    static func isShortReferBack(_ text: String) -> Bool {
        let words = lowercaseWords(text)
        let plural: Set<String> = ["them", "those", "these"]
        if words.contains(where: { plural.contains($0) }) { return words.count <= pluralReferBackWords }
        return refersBack(text) && words.count <= shortReferBackWords
    }

    /// A question about video ("what is a video codec?") is not one.
    static func isVideoRequest(_ utterance: String) -> Bool {
        // Cheap first: this runs on every turn.
        guard utterance.range(of: "video", options: .caseInsensitive) != nil else { return false }
        let words = lowercaseWords(utterance)
        let questionWords: Set<String> = ["how", "what", "why", "when", "where", "which", "who",
                                          "did", "does", "do"]
        guard let first = words.first, !questionWords.contains(first),
              let video = words.firstIndex(where: { $0 == "video" || $0 == "videos" }) else { return false }
        let verbs: Set<String> = ["make", "create", "render", "produce", "generate", "record"]
        return words[..<video].contains { verbs.contains($0) }
    }

    static func refersBack(_ text: String) -> Bool {
        let backReferences: Set<String> = ["it", "its", "them", "those", "these", "they"]
        return lowercaseWords(text).contains { backReferences.contains($0) }
    }

    static func namesSomething(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0.isWhitespace })
        return words.enumerated().contains { index, word in
            if word.contains(where: { $0.isNumber || $0 == "#" || $0 == "/" || $0 == "_" }) { return true }
            if word.dropLast().contains(".") { return true }
            let isPronoun = word == "I" || word.hasPrefix("I'")
            return index > 0 && word.first?.isUppercase == true && !isPronoun
        }
    }

    private static func lowercaseWords(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
    }

    static func sameRequest(_ lhs: String, _ rhs: String) -> Bool {
        func normalized(_ text: String) -> String {
            text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        let left = normalized(lhs)
        return !left.isEmpty && left == normalized(rhs)
    }

    /// Jev decides offers; this list only presses the waiting sheet without waiting for Jev.
    static func isPlainYesToDispatchSheet(_ utterance: String) -> Bool {
        let words = utterance.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty, words.count <= 6 else { return false }
        guard words.allSatisfy({ sheetYesWords.contains($0) }) else { return false }
        return words.contains { sheetYesCores.contains($0) }
    }

    private static let sheetYesCores: Set<String> = [
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "go", "proceed", "continue",
        "fine", "alright", "absolutely", "correct", "agreed",
    ]
    private static let sheetYesWords: Set<String> = sheetYesCores.union([
        "for", "now", "ahead", "do", "it", "please", "that", "sounds", "good", "right",
        "carry", "on", "then", "just", "the", "great", "perfect", "all",
    ])

    /// Wider than `refersBack`, which leaves out "that" and "this".
    public static func pointsBack(_ text: String) -> Bool {
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
        return !words.isDisjoint(with: ["it", "that", "this", "those", "these", "them"])
    }
}
