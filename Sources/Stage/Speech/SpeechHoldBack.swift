import Foundation
import Base
import RuntimeCore

/// Holds spans `SpokenText.filtered` can only match whole (code, links, emphasis, tables, number +
/// unit) until complete, so per-word filtering never speaks backticks or URLs. Every hold has a
/// cap.
public struct SpeechHoldBack: Sendable {

    /// Characters, counted from the marker.
    static let emphasisCap = 60
    /// Characters, counted from `[`.
    static let linkCap = 200
    /// Characters.
    static let tableCap = 180
    /// Past this the backtick is taken as stray and the dropped text is spoken.
    static let inlineSwallowCap = 200

    private enum LinkPhase: Sendable { case text, bracketClosed, url }

    private enum State: Sendable {
        case plain
        case inline(open: Int, inner: Int)
        /// `dropped` is kept in case no closing backtick comes.
        case swallowInline(dropped: String)
        case swallowFence(ticks: Int)
        case link(open: Int, phase: LinkPhase)
        case emphasis(open: Int, marker: Character, double: Bool, closing: Int)
    }

    private struct Run: Sendable {
        let character: Character
        var count: Int
        let start: Int
    }

    private var stripper = ToolMarkupStripper()
    private var current = ""
    private var state: State = .plain
    private var run: Run?
    private var lastWasSpace = true
    private var glue: String?
    private var table: String?
    private var atSentenceStart = true
    private var atStreamStart = true

    public init() {}

    public mutating func accept(_ delta: String) -> [String] {
        var out: [String] = []
        feed(stripper.feed(delta), into: &out)
        return out
    }

    /// A fenced block that never closed stays dropped: it was already named.
    public mutating func flush() -> String? {
        var out: [String] = []
        feed(stripper.finish(), into: &out)
        run = nil

        var held: [String] = []
        if let table { held.append(table) }
        if let glue { held.append(glue) }
        switch state {
        case .plain, .inline, .link, .emphasis:
            held.append(current)
        case let .swallowInline(dropped):
            held.append(dropped)
        case .swallowFence:
            break
        }
        let rest = held.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty, let checked = checked(rest) { out.append(checked) }

        self = SpeechHoldBack()
        let tail = out.joined(separator: " ")
        return tail.isEmpty ? nil : tail
    }

    // MARK: - Characters

    private mutating func feed(_ text: String, into out: inout [String]) {
        for character in text {
            if character.isWhitespace {
                if lastWasSpace { continue }
                lastWasSpace = true
                step(" ", into: &out)
            } else {
                lastWasSpace = false
                step(character, into: &out)
            }
        }
    }

    private mutating func step(_ c: Character, into out: inout [String]) {
        switch state {
        case .plain:
            plain(c, into: &out)

        case let .inline(open, inner):
            current.append(c)
            if c == "`" { state = .plain; return }
            let count = inner + 1
            guard count > SpokenText.maxSpokenInlineCode else {
                state = .inline(open: open, inner: count)
                return
            }
            let prefix = String(current.prefix(open))
            let dropped = String(current.dropFirst(open))
            current = ""
            state = .swallowInline(dropped: dropped)
            completeWord(prefix + SpokenText.longInlineCodeSpoken, into: &out)

        case var .swallowInline(dropped):
            if c == "`" { state = .plain; return }
            dropped.append(c)
            if dropped.count > Self.inlineSwallowCap {
                // A stray backtick: speak what was dropped after all.
                state = .plain
                current = "`"
                for character in dropped.dropFirst() { step(character, into: &out) }
            } else {
                state = .swallowInline(dropped: dropped)
            }

        case let .swallowFence(ticks):
            if c == "`" {
                state = ticks + 1 == 3 ? .plain : .swallowFence(ticks: ticks + 1)
            } else {
                state = .swallowFence(ticks: 0)
            }

        case let .link(open, phase):
            current.append(c)
            if current.count - open > Self.linkCap { release(open: open, length: 1, into: &out); return }
            switch phase {
            case .text:
                if c == "]" { state = .link(open: open, phase: .bracketClosed) }
            case .bracketClosed:
                if c == "(" { state = .link(open: open, phase: .url) }
                else { release(open: open, length: 1, into: &out) }
            case .url:
                if c == ")" { state = .plain }
            }

        case let .emphasis(open, marker, double, closing):
            if c == marker {
                current.append(c)
                if !double || closing + 1 == 2 { state = .plain; return }
                state = .emphasis(open: open, marker: marker, double: double, closing: closing + 1)
                return
            }
            if closing > 0 {
                // A single marker inside a double span is not what the filter matches.
                state = .plain
                plain(c, into: &out)
                return
            }
            current.append(c)
            if current.count - open > Self.emphasisCap {
                release(open: open, length: double ? 2 : 1, into: &out)
            }
        }
    }

    private mutating func plain(_ c: Character, into out: inout [String]) {
        if let pending = run, pending.character != c {
            resolve(pending, next: c)
            run = nil
            if case .plain = state {} else { step(c, into: &out); return }
        }
        switch c {
        case " ":
            let word = current
            current = ""
            completeWord(word, into: &out)
        case "`", "*", "_":
            current.append(c)
            if var pending = run {
                pending.count += 1
                run = pending
            } else {
                run = Run(character: c, count: 1, start: current.count - 1)
            }
            if c == "`", let pending = run, pending.count == 3 {
                let prefix = String(current.prefix(pending.start))
                run = nil
                current = ""
                state = .swallowFence(ticks: 0)
                completeWord(prefix.isEmpty ? SpokenText.fencedCodeSpoken
                             : prefix + " " + SpokenText.fencedCodeSpoken, into: &out)
            }
        case "[":
            current.append(c)
            state = .link(open: current.count - 1, phase: .text)
        default:
            current.append(c)
        }
    }

    /// A marker followed by a space opens nothing.
    private mutating func resolve(_ pending: Run, next: Character) {
        guard !next.isWhitespace else { return }
        let previous: Character? = pending.start > 0
            ? current[current.index(current.startIndex, offsetBy: pending.start - 1)] : nil
        let previousIsWordCharacter = previous.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
        switch pending.character {
        case "`":
            if pending.count == 1 { state = .inline(open: pending.start, inner: 0) }
        case "*":
            if pending.count >= 2 {
                state = .emphasis(open: pending.start, marker: "*", double: true, closing: 0)
            } else if !previousIsWordCharacter {
                state = .emphasis(open: pending.start, marker: "*", double: false, closing: 0)
            }
        case "_":
            guard !previousIsWordCharacter, pending.count <= 2 else { return }
            state = .emphasis(open: pending.start, marker: "_", double: pending.count == 2, closing: 0)
        default:
            break
        }
    }

    /// The opening marker becomes plain text and the rest is re-read as plain text.
    private mutating func release(open: Int, length: Int, into out: inout [String]) {
        let rest = String(current.dropFirst(open + length))
        current = String(current.prefix(open + length))
        state = .plain
        run = nil
        for character in rest { step(character, into: &out) }
    }

    // MARK: - Words

    private mutating func completeWord(_ word: String, into out: inout [String]) {
        guard !word.isEmpty else { return }

        if let held = table {
            let joined = held + " " + word
            if Self.endsOnTerminator(word) || joined.count >= Self.tableCap {
                table = nil
                emit(joined, into: &out)
            } else {
                table = joined
            }
            return
        }
        if Self.isTableWord(word) {
            let joined = glue.map { $0 + " " + word } ?? word
            glue = nil
            if Self.endsOnTerminator(word) { emit(joined, into: &out) } else { table = joined }
            return
        }
        if let held = glue {
            glue = nil
            if Self.isLineMarker(held) || Self.isUnit(word) {
                emit(held + " " + word, into: &out)
                return
            }
            emit(held, into: &out)
        }
        if (atSentenceStart && Self.isLineMarker(word)) || Self.isNumber(word) {
            glue = word
            return
        }
        emit(word, into: &out)
    }

    private mutating func emit(_ piece: String, into out: inout [String]) {
        let text = checked(piece)
        atStreamStart = false
        guard let text else { return }
        out.append(text)
        atSentenceStart = Self.endsOnTerminator(text)
    }

    /// The filter returns an input it would fully erase unchanged, so a lone word is filtered
    /// between two neutral words.
    private func checked(_ piece: String) -> String? {
        let sentinel = "x"
        let framed = atStreamStart ? piece + " " + sentinel : sentinel + " " + piece + " " + sentinel
        let filtered = SpokenText.filtered(framed, limit: .max)
        guard filtered.hasSuffix(sentinel),
              atStreamStart || filtered.hasPrefix(sentinel) else { return piece }
        let inner = filtered.dropLast(sentinel.count).dropFirst(atStreamStart ? 0 : sentinel.count)
            .trimmingCharacters(in: .whitespaces)
        if inner.isEmpty { return nil }
        let alone = SpokenText.filtered(piece, limit: .max)
        return Self.squeezed(alone) == Self.squeezed(inner) ? piece : inner
    }

    // MARK: - Word shapes

    private static func squeezed(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    private static func endsOnTerminator(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last == "." || last == "!" || last == "?"
    }

    /// A pipe inside a word ("A|B") is the filter's "or" and needs no hold.
    private static func isTableWord(_ word: String) -> Bool {
        word != "||" && (word.first == "|" || word.last == "|")
    }

    private static func isLineMarker(_ word: String) -> Bool {
        word.range(of: #"^(#{1,6}|>|[-*+]|\d+\.)$"#, options: .regularExpression) != nil
    }

    private static func isNumber(_ word: String) -> Bool {
        word.range(of: #"(?:^|[^0-9A-Za-z])\d+(?:\.\d+)?$"#, options: .regularExpression) != nil
    }

    private static func isUnit(_ word: String) -> Bool {
        if word.hasPrefix("%") { return true }
        let letters = word.prefix(while: \.isLetter)
        guard SpokenText.unitNames[String(letters)] != nil else { return false }
        guard let after = word.dropFirst(letters.count).first else { return true }
        return !(after.isLetter || after.isNumber)
    }
}
