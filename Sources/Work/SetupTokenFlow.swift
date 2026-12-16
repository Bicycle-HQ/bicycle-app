import Base
import Runtime
import KnowledgeBase
import Foundation

/// Reads `claude setup-token` output (pure, so testable without a pty). The CLI paints a screen:
/// words are separated by cursor moves, the full URL is only in an OSC 8 target, and it repaints earlier lines.
public enum SetupTokenFlow {

    // MARK: - Rendering the painted screen back to text

    /// Cursor moves become whitespace; dropping them welds words together.
    public static func plainText(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)

        var index = raw.startIndex
        while index < raw.endIndex {
            let character = raw[index]

            guard character == "\u{1B}" else {
                // The CLI ends lines with `\r\r\n`; CR becomes LF.
                out.append(character == "\r" ? "\n" : character)
                index = raw.index(after: index)
                continue
            }

            let afterEscape = raw.index(after: index)
            guard afterEscape < raw.endIndex else { break }

            switch raw[afterEscape] {
            case "[":
                var cursor = raw.index(after: afterEscape)
                while cursor < raw.endIndex, !isCSIFinalByte(raw[cursor]) {
                    cursor = raw.index(after: cursor)
                }
                guard cursor < raw.endIndex else { index = raw.endIndex; continue }
                switch raw[cursor] {
                case "C", "D", "G", "H", "f", "`":  out.append(" ")
                case "A", "B", "E", "F", "d":       out.append("\n")
                default:                            break
                }
                index = raw.index(after: cursor)

            case "]":
                // OSC runs to BEL or ST; its payload is never visible text.
                index = skipOSC(raw, from: index)

            default:
                index = raw.index(after: afterEscape)
            }
        }
        return out
    }

    private static func isCSIFinalByte(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1
        else { return false }
        return scalar.value >= 0x40 && scalar.value <= 0x7E
    }

    private static func skipOSC(_ raw: String, from start: String.Index) -> String.Index {
        var cursor = raw.index(start, offsetBy: 2, limitedBy: raw.endIndex) ?? raw.endIndex
        while cursor < raw.endIndex {
            if raw[cursor] == "\u{07}" { return raw.index(after: cursor) }
            if raw[cursor] == "\u{1B}" {
                let next = raw.index(after: cursor)
                if next < raw.endIndex, raw[next] == "\\" { return raw.index(after: next) }
            }
            cursor = raw.index(after: cursor)
        }
        return raw.endIndex
    }

    // MARK: - The authorization URL

    /// The hyperlink target wins: the visible label is truncated before `state` and `code_challenge`.
    public static func authorizationURL(in buffer: String) -> URL? {
        if let fromHyperlink = firstHyperlinkTarget(in: buffer) { return fromHyperlink }
        return firstHTTPSURL(in: plainText(buffer))
    }

    private static func firstHyperlinkTarget(in buffer: String) -> URL? {
        var searchStart = buffer.startIndex
        while let marker = buffer.range(of: "\u{1B}]8;", range: searchStart..<buffer.endIndex) {
            let terminator = skipOSC(buffer, from: marker.lowerBound)
            let payload = buffer[marker.upperBound..<terminator]
            if let separator = payload.firstIndex(of: ";") {
                var uri = payload[payload.index(after: separator)...]
                while let last = uri.last, last == "\\" || last == "\u{1B}" || last == "\u{07}" {
                    uri = uri.dropLast()
                }
                let candidate = String(uri)
                if candidate.hasPrefix("https://") || candidate.hasPrefix("http://"),
                   let url = URL(string: candidate) {
                    return url
                }
            }
            searchStart = terminator
        }
        return nil
    }

    private static func firstHTTPSURL(in text: String) -> URL? {
        guard let start = text.range(of: "https://") else { return nil }
        let tail = text[start.lowerBound...]
        let end = tail.firstIndex { $0.isWhitespace || $0.isNewline } ?? tail.endIndex
        return URL(string: String(tail[tail.startIndex..<end]))
    }

    // MARK: - What the CLI says about itself

    public static func announcedBrowserLaunch(in buffer: String) -> Bool {
        let text = normalised(buffer)
        return text.contains("opening browser")
    }

    /// Painted one word at a time with column jumps.
    public static func looksLikeCodePrompt(_ buffer: String) -> Bool {
        let text = normalised(buffer)
        return text.contains("paste code here")
            || text.contains("paste the code here")
            || text.contains("paste your code here")
    }

    /// Collapsing whitespace keeps matches independent of terminal width.
    private static func normalised(_ buffer: String) -> String {
        plainText(buffer)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: - The token

    /// Matched on the token's shape, not the label: the CLI's hint prints `CLAUDE_CODE_OAUTH_TOKEN=<token>` literally.
    /// The length floor rejects partial tokens left by a redraw.
    public static func extractToken(in buffer: String) -> String? {
        // Raw buffer: the painter wraps the token across rows, so control-only gaps between runs are joined.
        let scalars = Array(buffer.unicodeScalars)
        let alphabet = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let prefix = Array(tokenPrefix.unicodeScalars)

        var i = 0
        while i <= scalars.count - prefix.count {
            guard Array(scalars[i..<i+prefix.count]) == prefix else { i += 1; continue }
            var token = ""
            var j = i
            while true {
                while j < scalars.count, alphabet.contains(scalars[j]) {
                    token.unicodeScalars.append(scalars[j]); j += 1
                }
                // Already plausible: the next run is prose.
                if token.count >= minimumTokenLength { break }
                var k = j
                var crossed = false
                gap: while k < scalars.count {
                    let sc = scalars[k]
                    if sc == "\u{1B}" {
                        // OSC would carry printable text, so it ends the gap.
                        k += 1
                        if k < scalars.count, scalars[k] == "[" {
                            k += 1
                            while k < scalars.count {
                                let f = scalars[k]; k += 1
                                if (0x40...0x7E).contains(f.value), !("0"..."9" ~= Character(f)), f != ";", f != "?" { break }
                            }
                        } else { k += 1 }
                        continue gap
                    }
                    if sc == "\r" || sc == "\n" || sc == " " { k += 1; continue gap }
                    if alphabet.contains(sc) { crossed = true }
                    break gap
                }
                guard crossed, k > j else { break }
                j = k
            }
            if token.count >= minimumTokenLength { return token }
            i += prefix.count
        }
        return nil
    }

    /// Log-safe: credential runs of 16+ chars become «runN» and control characters become glyphs.
    public static func redactedDump(_ buffer: String) -> String {
        // CSI kept as a unit, or its digits merge into the neighbouring run.
        var out = ""
        var run = ""
        let alphabet = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        func flush() {
            if run.count >= 16 { out += "«run\(run.count)»" } else { out += run }
            run = ""
        }
        var index = buffer.startIndex
        while index < buffer.endIndex {
            let ch = buffer[index]
            if ch == "\u{1B}" {
                flush()
                var seq = "␛"
                var cursor = buffer.index(after: index)
                if cursor < buffer.endIndex, buffer[cursor] == "[" || buffer[cursor] == "]" {
                    seq.append(buffer[cursor]); cursor = buffer.index(after: cursor)
                    while cursor < buffer.endIndex {
                        let c = buffer[cursor]
                        seq.append(c); cursor = buffer.index(after: cursor)
                        if let ascii = c.asciiValue, ascii >= 0x40, ascii <= 0x7E,
                           !(c.isNumber || c == ";" || c == "?") { break }
                    }
                }
                out += seq
                index = cursor
                continue
            }
            if isMember(ch, of: alphabet) { run.append(ch); index = buffer.index(after: index); continue }
            flush()
            switch ch {
            // CRLF is one Character in Swift and needs its own case.
            case "\r\n": out += "␍␊\n"
            case "\r": out += "␍"
            case "\n": out += "␊\n"
            default: out.append(ch)
            }
            index = buffer.index(after: index)
        }
        flush()
        return out
    }

    /// A token prefix that never reaches plausible length: the repaint-split failure.
    public static func sawTruncatedToken(in buffer: String) -> Bool {
        guard extractToken(in: buffer) == nil else { return false }
        let text = plainText(buffer)
        let alphabet = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        var searchStart = text.startIndex
        while let marker = text.range(of: tokenPrefix, range: searchStart..<text.endIndex) {
            var end = marker.upperBound
            while end < text.endIndex, isMember(text[end], of: alphabet) {
                end = text.index(after: end)
            }
            // Longer than the bare prefix, shorter than a credential.
            let length = text.distance(from: marker.lowerBound, to: end)
            if length > 20, length < minimumTokenLength { return true }
            searchStart = marker.upperBound
        }
        return false
    }

    /// Shared by OAuth tokens (`sk-ant-oat01-`) and console keys (`sk-ant-api03-`).
    private static let tokenPrefix = "sk-ant-"

    /// Real tokens are ~108 chars; a 79-char fragment once passed a lower floor and got 401.
    private static let minimumTokenLength = 96

    private static func isMember(_ character: Character, of set: CharacterSet) -> Bool {
        character.unicodeScalars.allSatisfy { set.contains($0) }
    }

    /// Same check as the CLI output, so the manual route accepts nothing the automatic one rejects.
    public static func isPlausibleToken(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        return extractToken(in: trimmed) == trimmed
    }
}
