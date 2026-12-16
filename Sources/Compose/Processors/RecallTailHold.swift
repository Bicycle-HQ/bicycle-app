import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Holds the unspoken tail of a first pass until the stream shows whether a `recall` follows; a recalled pass's last words were never meant for the person.
/// The first sentence passes untouched so first audio is never delayed.
struct RecallTailHold {
    /// `SpeechChunker`'s default; above it a chunker speaks without a sentence end, so the hold must not keep that text back.
    static let overflowCharacters = 180

    private(set) var held = ""
    private var firstSentence = ""
    private var pastFirstSentence = false
    /// The text block ended with text held. Its end goes on with that text.
    private(set) var blockEndPending = false

    mutating func feed(_ text: String) -> String {
        guard !pastFirstSentence else {
            held += text
            return takeComplete()
        }
        let before = firstSentence.count
        firstSentence += text
        guard let end = Self.firstSentenceEnd(in: firstSentence) else { return text }
        pastFirstSentence = true
        let split = firstSentence.distance(from: firstSentence.startIndex, to: end) - before
        firstSentence = ""
        let index = text.index(text.startIndex, offsetBy: Swift.max(0, Swift.min(split, text.count)))
        held = String(text[index...])
        return String(text[..<index]) + takeComplete()
    }

    /// `true` when nothing is held, so the block's end goes on at once.
    mutating func blockEnded() -> Bool {
        blockEndPending = !held.isEmpty
        return !blockEndPending
    }

    mutating func handOn() -> (text: String, blockEnded: Bool) {
        defer { held = ""; blockEndPending = false }
        return (held, blockEndPending)
    }

    /// A recall is coming: the held text is dropped and returned.
    mutating func drop() -> (text: String, blockEnded: Bool) {
        handOn()
    }

    private mutating func takeComplete() -> String {
        var out = ""
        if let end = Self.sentenceEnds(in: held).last {
            out = String(held[..<end])
            held = String(held[end...])
        }
        if held.count > Self.overflowCharacters,
           let space = held.lastIndex(where: \.isWhitespace) {
            out += held[..<space]
            held = String(held[space...])
        }
        return out
    }

    static func sentenceEnds(in text: String) -> [String.Index] {
        var ends: [String.Index] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            if ".!?".contains(text[index]), next < text.endIndex, text[next].isWhitespace {
                ends.append(text.index(after: next))
            }
            index = next
        }
        return ends
    }

    /// A list number ("1. ") is not a sentence to the chunker.
    static func firstSentenceEnd(in text: String) -> String.Index? {
        sentenceEnds(in: text).first { end in text[..<end].contains { $0.isLetter } }
    }
}
