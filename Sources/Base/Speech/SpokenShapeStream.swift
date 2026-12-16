import Foundation

/// `SpokenShape` applied while the reply streams. A possible list opener is held; three held sentences with no
/// second marker are released.
public struct SpokenShapeStream: Sendable, Equatable {
    public private(set) var spoken = ""
    /// `nil` unless a list was found.
    public private(set) var islandItems: [String]?

    /// Text after the last finished sentence.
    private var pending = ""
    /// Held because a list may be starting.
    private var held: [String] = []

    /// Set on a turn that makes no picture: a sentence claiming one is not spoken.
    public var dropsPictureClaims = false

    static let holdWithoutSecondMarker = 3

    public init() {}

    public var hasSpokenASentence: Bool {
        !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Returns what to speak now.
    public mutating func feed(_ text: String) -> String {
        pending += text
        let ns = pending as NSString
        guard let last = Self.matches(#"(?<=[.!?…])\s+"#, in: pending).last else { return "" }
        let cut = last.range.location + last.range.length
        let finished = ns.substring(to: cut)
        pending = ns.substring(from: cut)
        return accept(SpokenShape.sentences(in: finished))
    }

    /// The text block ended: pending text counts as a finished sentence.
    public mutating func flush() -> String {
        let rest = pending
        pending = ""
        return accept(SpokenShape.sentences(in: rest))
    }

    /// Returns what is left to speak: the rest of the gist when a list was held.
    public mutating func finish() -> String {
        var out = flush()
        guard !held.isEmpty else { return out }
        let heldText = held.joined(separator: " ")
        held = []
        // Read without cue markers; spoken as is when no list is found.
        let said = CueMarkers.strip(spoken).trimmingCharacters(in: .whitespacesAndNewlines)
        let heldWords = CueMarkers.strip(heldText)
        let full = said.isEmpty ? heldWords : said + " " + heldWords
        if let recital = SpokenShape.recitedList(in: full) {
            islandItems = recital.items
            let rest: String
            if recital.gist.hasPrefix(said) {
                rest = String(recital.gist.dropFirst(said.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                rest = SpokenShape.recitedList(in: heldWords)?.gist ?? ""
            }
            out += speak(rest)
        } else {
            out += speak(heldText)
        }
        return out
    }

    public mutating func discardUnspoken() {
        pending = ""
        held = []
    }

    // MARK: - Sentences

    /// Checks read sentences without cue markers (`⟨hl:KEY⟩`, `⟨hold⟩`); a sentence keeps them unless a check changed its words.
    private mutating func accept(_ sentences: [String]) -> String {
        var out = ""
        for sentence in sentences {
            let words = CueMarkers.strip(sentence)
            let promiseFree = SpokenShape.strippingPromises(words)
            let stripped = (promiseFree == words ? sentence : promiseFree)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = CueMarkers.strip(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            if dropsPictureClaims, SpokenShape.claimsPicture(clean) { continue }
            if !held.isEmpty || Self.mayOpenList(clean) {
                held.append(stripped)
                if held.count >= Self.holdWithoutSecondMarker,
                   !held.contains(where: { Self.hasSecondMarker(CueMarkers.strip($0)) }) {
                    let released = held.joined(separator: " ")
                    held = []
                    out += speak(released)
                }
                continue
            }
            // A list inside one sentence ("four things: A, B, C and D").
            if let recital = SpokenShape.recitedList(in: clean) {
                islandItems = recital.items
                out += speak(recital.gist)
                continue
            }
            out += speak(stripped)
        }
        return out
    }

    private mutating func speak(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let piece = text + " "
        spoken += piece
        return piece
    }

    private static let clauseStart = #"(?i)(?:^|(?<=[.!?;:,…]\s)|(?<=\band\s))"#

    /// A first marker, or a sentence that introduces what follows.
    static func mayOpenList(_ sentence: String) -> Bool {
        let patterns = [
            clauseStart + #"(?:first(?:ly)?\b[,:]?\s|one\b[,:]\s)"#,
            #"\(1\)"#,
            #"(?m)^\s*1[.)]\s"#,
            #":$"#,
        ]
        return patterns.contains { !matches($0, in: sentence).isEmpty }
    }

    static func hasSecondMarker(_ sentence: String) -> Bool {
        let patterns = [
            clauseStart + #"(?:second(?:ly)?\b|two\b[,:])"#,
            #"\(2\)"#,
            #"(?m)^\s*2[.)]\s"#,
        ]
        return patterns.contains { !matches($0, in: sentence).isEmpty }
    }

    private static func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }
}
