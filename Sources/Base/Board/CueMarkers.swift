import Foundation

// Cue markers: `⟨hl:KEY⟩` before the words about a block, `⟨hold⟩` before its nudge. Look-alike brackets count too.
// A marker is never spoken.

/// KEY is resolved against the turn's `CueTable` by `CueStream`.
public enum CueMarker: Sendable, Equatable {
    /// `label`: chip text after `|` (`⟨hl:n4|queued from A⟩`), 1–40 characters.
    case show(key: String, label: String? = nil)
    case hold
    /// `⟨pt:KEY⟩`: a laser circle around a window control (`ControlPointer`); KEY names a control, not a block.
    case point(key: String)
}

/// Streaming marker parser. Text before a bracket is released at once; after one it holds until the marker is decided.
public struct CueParser: Sendable {
    public enum Piece: Sendable, Equatable {
        case text(String)
        case marker(CueMarker)
        /// A span shaped like a marker that is not one (`⟨hl:⟩`), removed whole; carries the span for the trace.
        case malformed(String)
    }

    /// Includes the bracket.
    public static let heldLimit = 48

    private enum Opener { case bracket, ascii }

    private var opener: Opener?
    private var held = ""
    /// Characters held past `hl:KEY` since one no key holds.
    private var tailCount: Int?
    /// Label characters held past `hl:KEY|`.
    private var labelCount: Int?
    /// After a removal, a space that would double the one before it is dropped.
    private var afterRemoval = false
    private var lastWasSpace = false
    private var pieces: [Piece] = []
    private var text = ""

    public init() {}

    public var isHolding: Bool { opener != nil }

    public mutating func feed(_ delta: String) -> [Piece] {
        for character in delta { consume(character) }
        return takePieces()
    }

    /// A marker cut short is dropped; a bracket that opened no marker is dropped and the text after it released.
    public mutating func finish() -> [Piece] {
        if labelCount != nil {
            resolve(nil, span: held)
        } else if tailCount != nil {
            dropMarkerStart()
        } else if let opener {
            abandon(opener)
        }
        return takePieces()
    }

    // MARK: - Characters

    private static func isBracketOpen(_ c: Character) -> Bool { c == "⟨" || c == "〈" }
    private static func isBracketClose(_ c: Character) -> Bool { c == "⟩" || c == "〉" }

    private mutating func consume(_ character: Character) {
        guard let opener else {
            if Self.isBracketOpen(character) {
                start(.bracket, character)
            } else if character == "<" {
                start(.ascii, character)
            } else if Self.isBracketClose(character) {
                afterRemoval = true
            } else {
                emit(character)
            }
            return
        }
        // A newline or an over-long label drops the marker with its label: the label is never spoken.
        if let count = labelCount {
            held.append(character)
            if Self.closes(character, opener: opener, committed: true) {
                let body = String(held.dropFirst().dropLast())
                resolve(Self.marker(in: body), span: held)
            } else if character.isNewline || count >= Self.labelHeldLimit {
                resolve(nil, span: held)
            } else {
                labelCount = count + 1
            }
            return
        }
        // Past `hl:KEY`, a non-key character starts a short tail. A close inside it removes the whole span (`<hl:f1-2>`);
        // whitespace, a bracket or a long tail removes only the marker's start.
        if let tail = tailCount {
            if Self.closes(character, opener: opener, committed: true) {
                held.append(character)
                resolve(nil, span: held)
            } else if character.isWhitespace || Self.isBracketOpen(character) || character == "<"
                        || tail >= Self.tailLimit {
                held.append(character)
                dropMarkerStart()
            } else {
                held.append(character)
                tailCount = tail + 1
            }
            return
        }
        let committed = Self.asciiState(String(held.dropFirst())) == .committed
        switch opener {
        case .bracket:
            if Self.isBracketOpen(character) {
                abandon(.bracket)
                consume(character)
                return
            }
            held.append(character)
            // Past `hl:`, an ASCII `>` closes too.
            if Self.closes(character, opener: .bracket, committed: committed) {
                let body = String(held.dropFirst().dropLast())
                resolve(Self.marker(in: body), span: held)
                return
            }
            // A body that can no longer become `hold` or `hl:` is released at once. A tag-shaped body (`⟨foo`) is held
            // and removed whole if it closes; anything else (`〈논어〉`) is released as text.
            let body = String(held.dropFirst())
            switch Self.asciiState(body) {
            case .notMarker where Self.isTagShaped(body): break
            case .notMarker: releaseBracket()
            case .committed where character == "|" && Self.hasKeyBeforeBar(held): labelCount = 0
            case .committed where Self.pastColon(held) && !Self.fitsKey(character): tailCount = 1
            case .committed where held.count > Self.heldLimit: abandon(.bracket)
            case .committed, .undecided: break
            }
        case .ascii:
            held.append(character)
            // Past `hl:`, `⟩` and `〉` close too.
            if Self.closes(character, opener: .ascii, committed: committed) {
                let inner = String(held.dropFirst().dropLast())
                let state = Self.asciiState(inner)
                if state != .notMarker, let marker = Self.marker(in: inner) {
                    resolve(marker, span: held)
                } else if state == .committed {
                    resolve(nil, span: held)
                } else {
                    releaseHeld()
                }
                return
            }
            switch Self.asciiState(String(held.dropFirst())) {
            case .notMarker: releaseHeld()
            case .committed where character == "|" && Self.hasKeyBeforeBar(held): labelCount = 0
            case .committed where Self.pastColon(held) && !Self.fitsKey(character): tailCount = 1
            case .committed where held.count > Self.heldLimit: abandon(.ascii)
            case .committed, .undecided: break
            }
        }
    }

    /// The most characters a tail after `hl:KEY` may run before its close.
    static let tailLimit = 4

    /// Longer than `CueLabel.limit`, so a slightly too long label is still removed whole instead of spoken.
    static let labelHeldLimit = 80

    private static func hasKeyBeforeBar(_ held: String) -> Bool {
        guard held.last == "|", let colon = held.firstIndex(of: ":") else { return false }
        let key = held[held.index(after: colon)..<held.index(before: held.endIndex)]
            .trimmingCharacters(in: .whitespaces)
        return CueMarkers.isKey(key)
    }

    /// Past `hl:` either close counts, so a mismatched pair (`⟨hl:f1>`) leaks nothing.
    private static func closes(_ c: Character, opener: Opener, committed: Bool) -> Bool {
        switch opener {
        case .bracket: isBracketClose(c) || (committed && c == ">")
        case .ascii: c == ">" || (committed && isBracketClose(c))
        }
    }

    private static func isTagShaped(_ body: String) -> Bool {
        guard let first = body.first, body.count < heldLimit,
              first.isASCII, first.isLetter || first == "_" else { return false }
        var sawColon = false
        for c in body.dropFirst() {
            if c == ":" {
                guard !sawColon else { return false }
                sawColon = true
            } else if !(c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-")) {
                return false
            }
        }
        return true
    }

    private static func pastColon(_ held: String) -> Bool {
        guard let colon = held.firstIndex(of: ":") else { return false }
        return held.index(after: colon) < held.endIndex
    }

    private static func fitsKey(_ c: Character) -> Bool {
        c.isWhitespace || (c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-"))
    }

    /// Removes the bracket, `hl:` and the key so far; the rest goes on as text.
    private mutating func dropMarkerStart() {
        let span = held
        opener = nil
        held = ""
        tailCount = nil
        let colon = span.firstIndex(of: ":") ?? span.startIndex
        let afterColon = span[span.index(after: colon)...]
        let key = afterColon.drop(while: \.isWhitespace)
            .prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        let rest = afterColon[key.endIndex...]
        flushText()
        pieces.append(.malformed(String(span[..<key.endIndex])))
        afterRemoval = true
        for character in rest { consume(character) }
    }

    private mutating func start(_ kind: Opener, _ character: Character) {
        opener = kind
        held = String(character)
        tailCount = nil
        labelCount = nil
    }

    private mutating func emit(_ character: Character) {
        let isSpace = character == " "
        if afterRemoval, isSpace, lastWasSpace {
            afterRemoval = false
            return
        }
        afterRemoval = false
        lastWasSpace = isSpace
        text.append(character)
    }

    private mutating func resolve(_ marker: CueMarker?, span: String) {
        opener = nil
        held = ""
        tailCount = nil
        labelCount = nil
        flushText()
        pieces.append(marker.map { .marker($0) } ?? .malformed(span))
        afterRemoval = true
    }

    private mutating func releaseHeld() {
        let rest = held.dropFirst()
        opener = nil
        held = ""
        emit("<")
        for character in rest { consume(character) }
    }

    private mutating func releaseBracket() {
        let rest = held.dropFirst()
        opener = nil
        held = ""
        afterRemoval = true
        for character in rest { consume(character) }
    }

    /// A span that began a marker (`⟨h…`) is dropped; otherwise only the bracket goes.
    private mutating func abandon(_ kind: Opener) {
        let span = held
        opener = nil
        held = ""
        switch kind {
        case .bracket:
            let body = span.dropFirst().drop(while: \.isWhitespace)
            if body.first == "h" || body.hasPrefix("pt") {
                flushText()
                pieces.append(.malformed(span))
                afterRemoval = true
            } else {
                afterRemoval = true
                for character in span.dropFirst() { consume(character) }
            }
        case .ascii:
            if Self.asciiState(String(span.dropFirst())) == .committed {
                flushText()
                pieces.append(.malformed(span))
                afterRemoval = true
            } else {
                emit("<")
                for character in span.dropFirst() { consume(character) }
            }
        }
    }

    private mutating func flushText() {
        guard !text.isEmpty else { return }
        pieces.append(.text(text))
        text = ""
    }

    private mutating func takePieces() -> [Piece] {
        flushText()
        defer { pieces = [] }
        return pieces
    }

    // MARK: - Bodies

    public static func marker(in body: String) -> CueMarker? {
        let trimmed = body.trimmingCharacters(in: .whitespaces)
        if trimmed == "hold" { return .hold }
        let point = trimmed.hasPrefix("pt")
        guard trimmed.hasPrefix("hl") || point else { return nil }
        let afterHL = trimmed.dropFirst(2).drop(while: \.isWhitespace)
        guard afterHL.first == ":" else { return nil }
        let rest = String(afterHL.dropFirst())
        // An empty or too long label drops the whole marker. `pt:KEY` takes no label.
        if let bar = rest.firstIndex(of: "|") {
            guard !point else { return nil }
            let key = rest[..<bar].trimmingCharacters(in: .whitespaces)
            guard CueMarkers.isKey(key), let label = CueLabel.clean(String(rest[rest.index(after: bar)...]))
            else { return nil }
            return .show(key: key, label: label)
        }
        let key = rest.trimmingCharacters(in: .whitespaces)
        guard CueMarkers.isKey(key) else { return nil }
        return point ? .point(key: key) : .show(key: key)
    }

    private enum ASCIIState { case undecided, committed, notMarker }

    private static func asciiState(_ body: String) -> ASCIIState {
        let b = String(body.drop(while: \.isWhitespace))
        if b.isEmpty || "hold".hasPrefix(b) || "hl".hasPrefix(b) || "pt".hasPrefix(b) { return .undecided }
        if b.hasPrefix("hold") {
            return b.trimmingCharacters(in: .whitespaces) == "hold" ? .undecided : .notMarker
        }
        if b.hasPrefix("hl") || b.hasPrefix("pt") {
            let rest = b.dropFirst(2).drop(while: \.isWhitespace)
            if rest.isEmpty { return .undecided }
            return rest.first == ":" ? .committed : .notMarker
        }
        return .notMarker
    }
}

public enum CueMarkers {
    /// `[A-Za-z_][A-Za-z0-9_-]{0,39}`. Never `.`, `#` or `:`, so the chunker never sees a sentence end.
    /// `-` is allowed so ids like `island-main` do not leave "-main" in the spoken reply.
    public static func isKey(_ key: String) -> Bool {
        guard let first = key.first, key.count <= 40,
              first.isASCII, first.isLetter || first == "_" else { return false }
        return key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    public static func canonical(_ marker: CueMarker) -> String {
        switch marker {
        case let .show(key, label): label.map { "⟨hl:\(key)|\($0)⟩" } ?? "⟨hl:\(key)⟩"
        case .hold: "⟨hold⟩"
        case let .point(key): "⟨pt:\(key)⟩"
        }
    }

    /// For copies of a reply that never stream (history, router, held offer, island author).
    public static func strip(_ text: String) -> String {
        guard text.contains(where: { $0 == "⟨" || $0 == "⟩" || $0 == "〈" || $0 == "〉" || $0 == "<" }) else {
            return text
        }
        var parser = CueParser()
        return (parser.feed(text) + parser.finish()).map { piece -> String in
            if case let .text(value) = piece { return value }
            return ""
        }.joined()
    }
}

/// Rewrites every marker form as `⟨hl:KEY⟩`/`⟨hold⟩` before `ToolMarkupStripper`, which would read `<hl:invoke>` as a tool tag.
public struct CueMarkerCanonicalizer: Sendable {
    private var parser = CueParser()

    public init() {}

    public mutating func feed(_ delta: String) -> String {
        Self.render(parser.feed(delta))
    }

    public mutating func finish() -> String {
        Self.render(parser.finish())
    }

    private static func render(_ pieces: [CueParser.Piece]) -> String {
        pieces.map { piece in
            switch piece {
            case let .text(value): value
            // No reply waits for its island; holds are removed.
            case .marker(.hold): ""
            case let .marker(marker): CueMarkers.canonical(marker)
            case .malformed: ""
            }
        }.joined()
    }
}

/// One reply's markers resolved against the offered table: clean text plus each cue at its words' offset.
public struct CueStream: Sendable {
    public enum Output: Sendable, Equatable {
        case text(String)
        case cue(CueFrame.Kind, offset: Int)
    }

    public var table: CueTable?
    private var parser = CueParser()
    private var offset = 0
    private var pending: [CueFrame.Kind] = []
    private var inReply = false
    private var sawModelShow = false
    /// First mention only.
    private var inferredKeys: Set<String> = []
    private var inferredThisSentence = false
    private var held = ""
    public private(set) var drops: [String] = []

    public init(table: CueTable? = nil) {
        self.table = table
    }

    /// A start while a reply is still open resolves and returns what the parser holds.
    @discardableResult
    public mutating func replyStarted() -> [Output] {
        let out = inReply ? handle(parser.finish()) + flushHeld() : []
        parser = CueParser()
        offset = 0
        held = ""
        inferredThisSentence = false
        if !inReply {
            pending = []
            sawModelShow = false
            inferredKeys = []
        }
        inReply = true
        return out
    }

    public mutating func feed(_ delta: String) -> [Output] {
        handle(parser.feed(delta))
    }

    /// A show cue still waiting for words is dropped: the next block's words come seconds later and are not its words.
    public mutating func blockEnded() -> [Output] {
        let out = handle(parser.finish()) + flushHeld()
        pending.removeAll { kind in
            guard case .show = kind else { return false }
            drops.append("cue dropped \(Self.describe(kind)) reason=at text block end")
            return true
        }
        return out
    }

    public mutating func replyEnded() -> [Output] {
        let out = handle(parser.finish()) + flushHeld()
        for kind in pending { drops.append("cue dropped \(Self.describe(kind)) reason=no words after it") }
        inReply = false
        replyStarted()
        inReply = false
        return out
    }

    public mutating func takeDrops() -> [String] {
        defer { drops = [] }
        return drops
    }

    private mutating func handle(_ pieces: [CueParser.Piece]) -> [Output] {
        var out: [Output] = []
        for piece in pieces {
            if case let .text(value) = piece {
                out += infer(value, final: false)
                continue
            }
            out += flushHeld()
            switch piece {
            case .text:
                break
            case let .marker(.show(key, label)):
                sawModelShow = true
                guard let address = table?.address(for: key) else {
                    drops.append("cue dropped key=\(key) reason=\(table == nil ? "no table" : "unknown")")
                    continue
                }
                pending.removeAll { if case let .show(shown) = $0 { !ControlPointer.isPointer(shown) } else { false } }
                // The label rides on the address to the fire seam.
                pending.append(.show(CueLabel.attach(label, to: address)))
            case .marker(.hold):
                // Holds are off.
                drops.append("cue dropped hold reason=holds are off")
            case let .marker(.point(key)):
                // A window control is not a table row, so it never ends a waiting show cue.
                guard ControlPointer.isControl(key) else {
                    drops.append("cue dropped point=\(key) reason=unknown control")
                    continue
                }
                pending.append(.show(ControlPointer.address(key)))
            case let .malformed(span):
                drops.append("cue dropped span=\(span) reason=malformed")
            }
        }
        return out
    }

    /// Holds back text whose end may still become a label phrase. `final`: no more words follow.
    private mutating func infer(_ value: String, final: Bool) -> [Output] {
        held += value
        var out: [Output] = []
        guard let table, !sawModelShow, !CueInference.phrases(in: table, excluding: inferredKeys).isEmpty else {
            let all = held
            held = ""
            return release(all)
        }
        while true {
            let phrases = CueInference.phrases(in: table, excluding: inferredKeys)
            let words = CueInference.words(in: held, final: final)
            guard let match = CueInference.firstMatch(words, phrases: phrases, blocked: inferredThisSentence,
                                                     final: final)
            else {
                let keep = final ? held.endIndex : CueInference.holdStart(words, phrases: phrases, in: held)
                out += release(String(held[..<keep]))
                held = String(held[keep...])
                return out
            }
            out += release(String(held[..<match.range.lowerBound]))
            out.append(.cue(.show(match.address), offset: offset))
            inferredKeys.insert(match.key)
            let named = String(held[match.range])
            drops.append("cue inferred key=\(match.key) phrase=\(named)")
            held = String(held[match.range.upperBound...])
            // Set before the words go out, so a phrase ending its sentence leaves the next one free.
            inferredThisSentence = true
            out += release(named)
        }
    }

    private mutating func flushHeld() -> [Output] {
        guard !held.isEmpty else { return [] }
        return infer("", final: true)
    }

    private mutating func release(_ value: String) -> [Output] {
        guard !value.isEmpty else { return [] }
        var out: [Output] = []
        if !pending.isEmpty, value.contains(where: { !$0.isWhitespace }) {
            let lead = value.prefix(while: \.isWhitespace).count
            for kind in pending { out.append(.cue(kind, offset: offset + lead)) }
            pending = []
        }
        offset += value.count
        out.append(.text(value))
        if CueInference.endsASentence(value) { inferredThisSentence = false }
        return out
    }

    private static func describe(_ kind: CueFrame.Kind) -> String {
        switch kind {
        case let .show(address): "key=\(address.part ?? "root")"
        }
    }
}

/// Infers show cues where a reply's words name a cue-table row, for models that write no markers.
enum CueInference {
    struct Word {
        let range: Range<String.Index>
        let norm: String
        let complete: Bool
        let endsSentence: Bool
    }

    struct Phrase {
        let key: String
        let address: Address
        let tokens: [String]
    }

    struct Match {
        let key: String
        let address: Address
        let range: Range<String.Index>
    }

    static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "of", "to", "in", "on", "for", "with", "at", "by", "from", "is",
        "are", "was", "be", "it", "its", "this", "that", "these", "those", "what", "which", "who", "how",
        "why", "when", "where", "you", "your", "our", "we", "my", "as", "into", "via", "then", "than",
        "not", "no", "so", "do", "does", "if", "but", "all", "can", "has", "have", "will", "about",
    ]

    static func normalize(_ token: Substring) -> String {
        let alnum: (Character) -> Bool = { $0.isLetter || $0.isNumber }
        guard let first = token.firstIndex(where: alnum), let last = token.lastIndex(where: alnum) else { return "" }
        return token[first...last].lowercased()
    }

    static func tokens(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(normalize).filter { !$0.isEmpty }
    }

    /// For a whiteboard arrow, only its label after the ends; `nil` when it has none.
    static func nameText(of row: CueTable.Row, surface: CueTable.Surface) -> String? {
        guard let quoted = CueTable.quotedText(of: row.label) else { return nil }
        guard surface == .whiteboard, row.label.hasPrefix("arrow ") else { return quoted }
        guard let arrow = quoted.range(of: " → "),
              let colon = quoted[arrow.upperBound...].range(of: ":") else { return nil }
        let own = quoted[colon.upperBound...].trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? nil : own
    }

    static func phrases(in table: CueTable, excluding: Set<String>) -> [Phrase] {
        let labelled: [(row: CueTable.Row, tokens: [String])] = table.rows.compactMap { row in
            guard row.key != "root", row.address.part != nil,
                  let text = nameText(of: row, surface: table.surface) else { return nil }
            let words = tokens(text)
            return words.isEmpty ? nil : (row, words)
        }
        var phrases: [Phrase] = []
        for (index, entry) in labelled.enumerated() {
            let words = entry.tokens
            switch words.count {
            case 1:
                let word = words[0]
                let elsewhere = table.rows.contains { $0.key != entry.row.key && tokens($0.label).contains(word) }
                if table.surface == .island, word.filter(\.isLetter).count >= 6, !stopwords.contains(word),
                   !CueTable.variantWords.contains(word), !elsewhere {
                    phrases.append(Phrase(key: entry.row.key, address: entry.row.address, tokens: words))
                }
            case 2:
                if !words.contains(where: stopwords.contains) {
                    phrases.append(Phrase(key: entry.row.key, address: entry.row.address, tokens: words))
                }
            default:
                phrases.append(Phrase(key: entry.row.key, address: entry.row.address, tokens: words))
            }
            guard words.count > 2 else { continue }
            for i in 0..<(words.count - 1) {
                let pair = [words[i], words[i + 1]]
                guard pair.allSatisfy({ $0.count >= 3 && !stopwords.contains($0) }) else { continue }
                let elsewhere = labelled.enumerated().contains { other in
                    other.offset != index && zip(other.element.tokens, other.element.tokens.dropFirst())
                        .contains { $0.0 == pair[0] && $0.1 == pair[1] }
                }
                if !elsewhere {
                    phrases.append(Phrase(key: entry.row.key, address: entry.row.address, tokens: pair))
                }
            }
        }
        var claimants: [[String]: Set<String>] = [:]
        for phrase in phrases { claimants[phrase.tokens, default: []].insert(phrase.key) }
        return phrases.filter { claimants[$0.tokens]?.count == 1 && !excluding.contains($0.key) }
    }

    static func words(in text: String, final: Bool) -> [Word] {
        var words: [Word] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard !text[index].isWhitespace else { index = text.index(after: index); continue }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
            let raw = text[start..<index]
            words.append(Word(range: start..<index, norm: normalize(raw),
                              complete: index < text.endIndex || final, endsSentence: endsSentence(raw)))
        }
        return words
    }

    static func endsSentence(_ token: Substring) -> Bool {
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]"]
        guard let last = token.last(where: { !closers.contains($0) }) else { return false }
        return ".!?…".contains(last)
    }

    static func endsASentence(_ text: String) -> Bool {
        text.split(whereSeparator: \.isWhitespace).contains(where: endsSentence)
    }

    /// Earliest complete phrase, longest first, in a sentence with no inferred cue. Unless `final`, waits while a longer
    /// phrase may still complete ("Voice" vs "Voice agent").
    static func firstMatch(_ words: [Word], phrases: [Phrase], blocked: Bool, final: Bool = false) -> Match? {
        var blocked = blocked
        for i in words.indices {
            if !blocked {
                var best: Phrase?
                for phrase in phrases where i + phrase.tokens.count <= words.count {
                    let span = words[i..<(i + phrase.tokens.count)]
                    guard span.last?.complete == true,
                          zip(span, phrase.tokens).allSatisfy({ $0.0.norm == $0.1 }) else { continue }
                    if phrase.tokens.count > (best?.tokens.count ?? 0) { best = phrase }
                }
                if let best {
                    let rest = words[i...]
                    let longerMayFollow = !final && phrases.contains { phrase in
                        phrase.tokens.count > best.tokens.count && opens(rest, phrase)
                    }
                    if longerMayFollow { return nil }
                    let last = words[i + best.tokens.count - 1]
                    return Match(key: best.key, address: best.address,
                                 range: words[i].range.lowerBound..<last.range.upperBound)
                }
            }
            if words[i].complete, words[i].endsSentence { blocked = false }
        }
        return nil
    }

    /// Earliest word from which the rest may still become a phrase; the end of the text when none.
    static func holdStart(_ words: [Word], phrases: [Phrase], in text: String) -> String.Index {
        let longest = phrases.map(\.tokens.count).max() ?? 0
        for i in max(0, words.count - longest)..<words.count {
            let tail = words[i...]
            if phrases.contains(where: { opens(tail, $0) }) { return words[i].range.lowerBound }
        }
        return text.endIndex
    }

    /// A cut-short word with no letters or digits starts nothing.
    static func opens(_ tail: ArraySlice<Word>, _ phrase: Phrase) -> Bool {
        guard tail.count <= phrase.tokens.count else { return false }
        if tail.count == phrase.tokens.count, tail.last?.complete == true { return false }
        return zip(tail, phrase.tokens).allSatisfy { word, token in
            word.complete ? word.norm == token : !word.norm.isEmpty && token.hasPrefix(word.norm)
        }
    }
}
