import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// The last text step before the cue stage: removes tool-call shapes and known markup, never words ("a<b", "List<String>" stay).
/// Removes tool-call tags with their content, markup tags keeping their words, `<!…>`/`<?…?>`/`<|…|>`, JSON objects, `[TOOL_CALLS]`-style tokens and code fences. Keeps cue markers.
/// Streaming: a `<` is held at most `tagLimit` characters; `finish()` drops a tool call cut off at the end of a block.
public struct OnlyWordsFilter: Sendable {
    /// The most text held after a `<` while it may still become a tag.
    static let tagLimit = 40
    /// The most text held after a tool-call tag while waiting for its
    /// closing tag.
    static let holdLimit = 400
    /// Tags whose content is a tool call: removed with what is between them.
    static let toolTags: Set<String> = [
        "invoke", "invoked", "invocation", "function_call", "function_calls", "functioncall", "tool_call",
        "tool_calls", "toolcall", "tool_use", "tool_result", "function_result", "function_results",
        "parameter", "parameters", "arguments",
    ]
    /// Formatting and speech-markup tags: removed, their words kept.
    static let markupTags: Set<String> = [
        "a", "abbr", "b", "big", "blockquote", "br", "center", "cite", "code", "dd", "del", "div", "dl", "dt",
        "em", "font", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "i", "img", "ins", "kbd", "li", "mark", "ol",
        "p", "pre", "q", "s", "samp", "small", "span", "strike", "strong", "sub", "sup", "table", "tbody", "td",
        "th", "thead", "tr", "tt", "u", "ul", "var",
        // SSML.
        "speak", "break", "prosody", "emphasis", "say-as", "phoneme", "audio", "voice", "lang", "w",
    ]
    /// The most text held after `{"` while waiting for the object to close.
    static let objectLimit = 600
    /// The most text held after `[` while waiting for `]`.
    static let bracketLimit = 40

    /// Something was removed.
    public private(set) var removedMarkup = false

    private var held: [Character] = []

    public init() {}

    /// Returns the text that may be released.
    public mutating func feed(_ delta: String) -> String {
        held.append(contentsOf: delta)
        return drain(final: false)
    }

    /// Releases what is still held at the end of a text block.
    public mutating func finish() -> String {
        drain(final: true)
    }

    public static func strip(_ text: String) -> String {
        var filter = OnlyWordsFilter()
        return filter.feed(text) + filter.finish()
    }

    // MARK: - Scanning

    private enum Read {
        /// Not markup: the character is text.
        case text
        /// Markup up to this index (exclusive): removed.
        case remove(Int)
        /// A cue marker up to this index (exclusive): kept as written.
        case keep(Int)
        /// Undecided until more text comes.
        case needMore
    }

    private mutating func drain(final: Bool) -> String {
        var out = ""
        let chars = held
        var i = 0
        while i < chars.count {
            let read: Read
            switch chars[i] {
            case "<": read = Self.tag(chars, at: i, final: final)
            case "{": read = Self.object(chars, at: i, final: final)
            case "[": read = Self.bracketToken(chars, at: i, final: final)
            case "`": read = Self.fence(chars, at: i, final: final)
            default: read = .text
            }
            switch read {
            case .text:
                out.append(chars[i])
                i += 1
            case let .remove(end):
                removedMarkup = true
                i = end
            case let .keep(end):
                out += String(chars[i..<end])
                i = end
            case .needMore:
                held = Array(chars[i...])
                return out
            }
        }
        held = []
        return out
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == ":" || character == "-"
            || character == "."
    }

    private static func tag(_ chars: [Character], at start: Int, final: Bool) -> Read {
        let next = start + 1
        guard next < chars.count else { return final ? .text : .needMore }
        let opener = chars[next]
        // `<!…>`, `<?…?>`, `<|…|>`: special tokens, never speech.
        if opener == "!" || opener == "?" || opener == "|" {
            let window = chars[next...].prefix(tagLimit)
            if let close = window.firstIndex(of: ">") { return .remove(close + 1) }
            if !final, chars.count - start <= tagLimit { return .needMore }
            return .text
        }
        let closing = opener == "/"
        var i = closing ? next + 1 : next
        guard i < chars.count else { return final ? .text : .needMore }
        guard chars[i].isLetter else { return .text }
        var name = ""
        while i < chars.count, isNameCharacter(chars[i]) { name.append(chars[i]); i += 1 }
        if isCueMarker(name, chars, from: i) {
            guard let close = chars[i...].prefix(tagLimit).firstIndex(of: ">") else {
                return final || chars.count - start > tagLimit ? .text : .needMore
            }
            return .keep(close + 1)
        }
        switch tagEnd(chars, from: i) {
        case .notATag:
            return .text
        case .incomplete:
            if !final, chars.count - start <= tagLimit { return .needMore }
            return .text
        case let .end(close, selfClosing):
            let lowered = name.lowercased()
            if isToolTag(lowered) {
                guard !closing, !selfClosing else { return .remove(close) }
                if let end = closingTag(lowered, in: chars, from: close) { return .remove(end) }
                if !final, chars.count - close <= holdLimit { return .needMore }
                // A tool call cut off by the end of the block is dropped,
                // not spoken; past the limit only its tag goes.
                return final ? .remove(chars.count) : .remove(close)
            }
            return markupTags.contains(lowered) ? .remove(close) : .text
        }
    }

    private enum TagEnd {
        case notATag
        case incomplete
        case end(Int, selfClosing: Bool)
    }

    /// Attributes written `key="value"` or `key='value'`, then `>` or `/>`. Bare words ("<b and b>") are not a tag.
    private static func tagEnd(_ chars: [Character], from start: Int) -> TagEnd {
        var i = start
        while true {
            let beforeSpace = i
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            guard i < chars.count else { return .incomplete }
            if chars[i] == ">" { return .end(i + 1, selfClosing: false) }
            if chars[i] == "/" {
                guard i + 1 < chars.count else { return .incomplete }
                return chars[i + 1] == ">" ? .end(i + 2, selfClosing: true) : .notATag
            }
            // An attribute needs a space before it.
            guard i > beforeSpace, chars[i].isLetter else { return .notATag }
            while i < chars.count, isNameCharacter(chars[i]) { i += 1 }
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            guard i < chars.count else { return .incomplete }
            guard chars[i] == "=" else { return .notATag }
            i += 1
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            guard i < chars.count else { return .incomplete }
            let quote = chars[i]
            guard quote == "\"" || quote == "'" else { return .notATag }
            i += 1
            while i < chars.count, chars[i] != quote { i += 1 }
            guard i < chars.count else { return .incomplete }
            i += 1
        }
    }

    /// A tool-call tag: a known name, or any name in a namespace (`ns:invoke`).
    private static func isToolTag(_ name: String) -> Bool {
        if toolTags.contains(name) { return true }
        guard let colon = name.lastIndex(of: ":") else { return false }
        return !name[..<colon].isEmpty && toolTags.contains(String(name[name.index(after: colon)...]))
            || name.hasPrefix("antml")
    }

    /// `hl:KEY`, as written between `<` and `>`: the name read so far is
    /// `hl` and a colon follows, or the name is `hl:KEY`.
    private static func isCueMarker(_ name: String, _ chars: [Character], from: Int) -> Bool {
        // `pt:KEY` points at a window control (`ControlPointer`).
        guard name.lowercased().hasPrefix("hl") || name.lowercased().hasPrefix("pt") else { return false }
        var text = name
        var i = from
        while i < chars.count, chars[i] != ">", text.count < tagLimit { text.append(chars[i]); i += 1 }
        let inner = text.trimmingCharacters(in: .whitespaces)
        guard inner.hasPrefix("hl") || inner.hasPrefix("pt") else { return false }
        let rest = inner.dropFirst(2).drop(while: \.isWhitespace)
        guard rest.first == ":" else { return false }
        return CueMarkers.isKey(rest.dropFirst().trimmingCharacters(in: .whitespaces))
    }

    /// The index just past `</name>` after `from`, within the hold limit.
    private static func closingTag(_ name: String, in chars: [Character], from: Int) -> Int? {
        guard !name.isEmpty else { return nil }
        let end = min(chars.count, from + holdLimit + name.count + 3)
        var i = from
        while i < end {
            if chars[i] == "<", i + 1 < chars.count, chars[i + 1] == "/" {
                var j = i + 2
                var candidate = ""
                while j < chars.count, isNameCharacter(chars[j]) { candidate.append(chars[j]); j += 1 }
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                if candidate.lowercased() == name, j < chars.count, chars[j] == ">" { return j + 1 }
            }
            i += 1
        }
        return nil
    }

    /// At a `{`: a JSON object (`{` then `"`) is removed whole; anything
    /// else is text.
    private static func object(_ chars: [Character], at start: Int, final: Bool) -> Read {
        var i = start + 1
        while i < chars.count, chars[i].isWhitespace { i += 1 }
        guard i < chars.count else { return final ? .text : .needMore }
        guard chars[i] == "\"" else { return .text }
        var depth = 0
        var inString = false
        var escaped = false
        for j in start..<chars.count {
            let character = chars[j]
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                continue
            }
            switch character {
            case "\"": inString = true
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return .remove(j + 1) }
            default: break
            }
        }
        if chars.count - start > objectLimit { return .text }
        // An object cut off by the end of the block is dropped, not spoken.
        return final ? .remove(chars.count) : .needMore
    }

    /// `[TOOL_CALLS]`-style tokens (capitals, at least one underscore) are removed; "[laughs]" is text.
    private static func bracketToken(_ chars: [Character], at start: Int, final: Bool) -> Read {
        var i = start + 1
        if i < chars.count, chars[i] == "/" { i += 1 }
        var body = ""
        while i < chars.count, chars[i] != "]" {
            let character = chars[i]
            guard (character.isLetter && character.isUppercase) || character == "_",
                  i - start <= bracketLimit else { return .text }
            body.append(character)
            i += 1
        }
        guard i < chars.count else { return final ? .text : .needMore }
        return body.contains("_") && body.count >= 3 ? .remove(i + 1) : .text
    }

    /// At a backtick: three or more open a code fence, removed with its
    /// content through the closing fence. Fewer are text.
    private static func fence(_ chars: [Character], at start: Int, final: Bool) -> Read {
        var ticks = 0
        while start + ticks < chars.count, chars[start + ticks] == "`" { ticks += 1 }
        if start + ticks == chars.count, ticks < 3, !final { return .needMore }
        guard ticks >= 3 else { return .text }
        var i = start + ticks
        while i + 2 < chars.count {
            if chars[i] == "`", chars[i + 1] == "`", chars[i + 2] == "`" {
                var end = i + 3
                while end < chars.count, chars[end] == "`" { end += 1 }
                // More backticks may still be coming.
                if end == chars.count, !final { return .needMore }
                return .remove(end)
            }
            i += 1
        }
        // A fence cut off by the end of the block is code, not speech.
        return final ? .remove(chars.count) : .needMore
    }
}
