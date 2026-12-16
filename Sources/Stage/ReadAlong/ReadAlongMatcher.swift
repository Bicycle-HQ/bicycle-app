import Foundation
import Base

/// Finds the written text that says the same as one spoken sentence: shared words over the longer
/// unit's word count. Sole owner of this decision.
public enum ReadAlongMatcher {
    /// Hand-picked.
    public static let cut = 0.8
    public static let clauseMinWords = 6
    /// Shorter sentences ("Bob replies.") are too common to point at one place.
    public static let sentenceMinWords = 4

    public struct Candidate: Equatable, Sendable {
        public let id: String
        public let text: String

        public init(id: String, text: String) {
            self.id = id
            self.text = text
        }
    }

    public struct Match: Equatable, Sendable {
        public let id: String
        public let text: String
        public let score: Double
    }

    public struct Result: Equatable, Sendable {
        public let match: Match?
        public let bestScore: Double
        public let bestID: String?
        public let spokenWords: Int
    }

    struct Unit: Equatable {
        let words: [String]
        let text: String
        let clause: Bool
    }

    // MARK: Words

    /// An apostrophe joins its word, so "don't" and "dont" match.
    public static func words(_ text: String) -> [String] {
        var out: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.append(scalar)
            } else if scalar == "'" || scalar == "\u{2019}" {
                continue
            } else if !current.isEmpty {
                out.append(String(current))
                current = String.UnicodeScalarView()
            }
        }
        if !current.isEmpty { out.append(String(current)) }
        return out
    }

    // MARK: Units

    /// A sentence ends at `.`/`!`/`?` + space or end, or a line break; a clause at `,` `;` `:` a dash or bracket, not "1,000".
    static func units(_ text: String) -> [Unit] {
        var result: [Unit] = []
        for sentence in sentences(text) {
            let sentenceWords = words(sentence)
            guard !sentenceWords.isEmpty else { continue }
            result.append(Unit(words: sentenceWords, text: sentence, clause: false))
            let clauses = Self.clauses(sentence)
            guard clauses.count > 1 else { continue }
            for clause in clauses {
                let clauseWords = words(clause)
                if clauseWords.count >= clauseMinWords {
                    result.append(Unit(words: clauseWords, text: clause, clause: true))
                }
            }
        }
        return result
    }

    static func sentences(_ text: String) -> [String] {
        split(text) { _, character, next in
            if character == "\n" { return true }
            guard character == "." || character == "!" || character == "?" else { return false }
            guard let next else { return true }
            // "3.5" does not end a sentence; ". " and ".\n" do.
            return next.isWhitespace || next == "\"" || next == "\u{201D}" || next == ")"
        }
    }

    static func clauses(_ sentence: String) -> [String] {
        split(sentence) { previous, character, next in
            switch character {
            case ";", ":", "\u{2014}", "\u{2013}", "(", ")":
                return true
            case ",":
                // "1,000" is one number.
                return !(previous?.isNumber == true && next?.isNumber == true)
            default:
                return false
            }
        }
    }

    private static func split(_ text: String,
                              isBreak: (_ previous: Character?, _ character: Character, _ next: Character?) -> Bool)
        -> [String] {
        let characters = Array(text)
        var pieces: [String] = []
        var current = ""
        for index in characters.indices {
            let character = characters[index]
            let previous = index > 0 ? characters[index - 1] : nil
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if isBreak(previous, character, next) {
                let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { pieces.append(piece) }
                current = ""
            } else {
                current.append(character)
            }
        }
        let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty { pieces.append(piece) }
        return pieces
    }

    // MARK: Score

    static func score(_ a: [String], _ b: [String]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var counts: [String: Int] = [:]
        for word in a { counts[word, default: 0] += 1 }
        var shared = 0
        for word in b {
            if let count = counts[word], count > 0 {
                shared += 1
                counts[word] = count - 1
            }
        }
        return Double(shared) / Double(max(a.count, b.count))
    }

    static func comparable(_ a: Unit, _ b: Unit) -> Bool {
        let shortest = min(a.words.count, b.words.count)
        return shortest >= ((a.clause || b.clause) ? clauseMinWords : sentenceMinWords)
    }

    /// A tie goes to the longer written unit, then the earlier candidate.
    public static func best(sentence: String, in candidates: [Candidate]) -> Result {
        let spoken = units(sentence)
        let spokenWords = words(sentence).count
        var best: (score: Double, length: Int, id: String, text: String)?
        for candidate in candidates {
            for written in units(candidate.text) {
                for said in spoken where comparable(said, written) {
                    let value = score(said.words, written.words)
                    if let current = best,
                       !(value > current.score || (value == current.score && written.words.count > current.length)) {
                        continue
                    }
                    best = (value, written.words.count, candidate.id, written.text)
                }
            }
        }
        guard let best else { return Result(match: nil, bestScore: 0, bestID: nil, spokenWords: spokenWords) }
        let match = best.score >= cut ? Match(id: best.id, text: best.text, score: best.score) : nil
        return Result(match: match, bestScore: best.score, bestID: best.id, spokenWords: spokenWords)
    }

    // MARK: Candidates

    /// One candidate per string literal; the page's `data-block-id` is the statement id.
    public static func islandCandidates(document: String) -> [Candidate] {
        var result: [Candidate] = []
        for raw in OpenUILang.oneStatementPerLine(document).split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            guard let id = OpenUILang.statementID(of: line), let equals = line.firstIndex(of: "=") else { continue }
            for literal in stringLiterals(in: String(line[line.index(after: equals)...]))
            where words(literal).count >= sentenceMinWords {
                result.append(Candidate(id: id, text: literal))
            }
        }
        return result
    }

    /// Double and single quotes both count, as `show.js` reads them.
    static func stringLiterals(in code: String) -> [String] {
        var result: [String] = []
        var iterator = Array(code).makeIterator()
        while let character = iterator.next() {
            guard character == "\"" || character == "'" else { continue }
            let quote = character
            var literal = ""
            var closed = false
            while let next = iterator.next() {
                if next == "\\" {
                    guard let escaped = iterator.next() else { break }
                    switch escaped {
                    case "n": literal.append("\n")
                    case "t": literal.append(" ")
                    default: literal.append(escaped)
                    }
                } else if next == quote {
                    closed = true
                    break
                } else {
                    literal.append(next)
                }
            }
            if closed || !literal.isEmpty { result.append(literal) }
        }
        return result
    }
}
