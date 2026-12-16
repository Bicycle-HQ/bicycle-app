import Foundation

// Positions in a reply's spoken text, measured identically by `ReplyProcessor` and `SpeakerSink`; Decide matches by position.

/// Counted in letters and digits only, so chunker spacing and cue removal do not move a position.
public enum SpokenUnits {
    public static func count(_ text: String) -> Int {
        text.reduce(0) { $0 + (Self.counts($1) ? 1 : 0) }
    }

    static func counts(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    /// Lowercased, in order.
    static func units(_ text: String) -> [Character] {
        text.lowercased().filter(counts)
    }
}

/// The reply (`LLMResponseStartFrame.replyID`) and the chunk's span.
public struct SpokenPosition: Sendable, Equatable {
    public let turn: UUID?
    public let reply: UUID
    public let start: Int
    public let length: Int
    public var end: Int { start + length }

    public init(turn: UUID?, reply: UUID, start: Int, length: Int) {
        self.turn = turn
        self.reply = reply
        self.start = start
        self.length = length
    }
}

public struct OfferSpan: Sendable, Equatable {
    public let reply: UUID
    public let start: Int
    public let end: Int
    /// Where the line's last sentence starts.
    public let lastStart: Int
    /// Each word's start, for the heard count.
    public let wordStarts: [Int]

    public init(reply: UUID, start: Int, end: Int, lastStart: Int, wordStarts: [Int]) {
        self.reply = reply
        self.start = start
        self.end = end
        self.lastStart = lastStart
        self.wordStarts = wordStarts
    }

    /// The line's last occurrence in `text` (as pushed, cue markers removed). If the model rephrased a fixed
    /// offer, the reply's last sentence stands in. `nil` when nothing to speak.
    public static func locate(line: String, in text: String, reply: UUID) -> OfferSpan? {
        locate(line: line, in: [(reply, text)], modelPhrased: true)
    }

    /// Last occurrence in the newest reply (oldest-first list) that holds the line verbatim: a late revision can
    /// follow the offer. Else, for a `modelPhrased` line, the newest reply's last sentence. `nil` otherwise.
    public static func locate(line: String, in replies: [(reply: UUID, text: String)],
                              modelPhrased: Bool) -> OfferSpan? {
        let needle = SpokenUnits.units(line)
        if !needle.isEmpty {
            for entry in replies.reversed() {
                let haystack = SpokenUnits.units(entry.text)
                guard needle.count <= haystack.count else { continue }
                var index = haystack.count - needle.count
                while index >= 0 {
                    if haystack[index ..< index + needle.count].elementsEqual(needle) {
                        return span(of: line, at: index, units: needle.count, reply: entry.reply)
                    }
                    index -= 1
                }
            }
        }
        guard modelPhrased else { return nil }
        // An offer is a question: the newest reply ending on one, else the newest with anything to speak.
        let spoken: [(reply: UUID, text: String)] = replies.filter { SpokenUnits.count($0.text) > 0 }
        guard let newest = spoken.last(where: { Self.endsOnQuestion($0.text) }) ?? spoken.last else { return nil }
        return lastSentence(of: newest)
    }

    private static func endsOnQuestion(_ text: String) -> Bool {
        let last = (SpokenShape.sentences(in: text).last ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        return last.hasSuffix("?") || last.hasSuffix("？")
    }

    private static func lastSentence(of newest: (reply: UUID, text: String)) -> OfferSpan? {
        let spoken = SpokenShape.sentences(in: newest.text).last ?? newest.text
        let units = SpokenUnits.count(spoken)
        guard units > 0 else { return nil }
        return span(of: spoken, at: SpokenUnits.count(newest.text) - units, units: units, reply: newest.reply)
    }

    private static func span(of spoken: String, at start: Int, units: Int, reply: UUID) -> OfferSpan {
        let lastSentence = SpokenShape.sentences(in: spoken).last ?? spoken
        let lastStart = start + units - SpokenUnits.count(lastSentence)
        var wordStarts: [Int] = []
        var offset = start
        for word in spoken.split(whereSeparator: { !SpokenUnits.counts($0) }) {
            wordStarts.append(offset)
            offset += word.count
        }
        return OfferSpan(reply: reply, start: start, end: start + units,
                         lastStart: max(start, lastStart), wordStarts: wordStarts)
    }
}
