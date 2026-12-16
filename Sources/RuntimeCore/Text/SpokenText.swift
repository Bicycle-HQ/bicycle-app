import Base
import Foundation

/// Everything spoken or notified is ear-friendly: no ids, paths, markdown or code read aloud.
/// Applied at `SpeechQueue.enqueue` and `SystemNotification.plan`; already-good prose passes
/// unchanged.
public enum SpokenText {

    // MARK: - Budgets

    /// About twenty seconds at 150 words per minute.
    public static let speechCharacterLimit = Utterance.partCharacterLimit

    public static let notificationTitleCharacterLimit = 64

    /// `NotificationBannerView` clamps to three lines.
    public static let notificationBodyCharacterLimit = 180

    // MARK: - Entry points

    public static func forSpeech(_ text: String) -> String {
        filtered(text, limit: speechCharacterLimit)
    }

    public static func forNotificationTitle(_ text: String) -> String {
        filtered(text, limit: notificationTitleCharacterLimit)
    }

    public static func forNotificationBody(_ text: String) -> String {
        filtered(text, limit: notificationBodyCharacterLimit)
    }

    /// `Int.max` applies every rule without clipping, for a mid-sentence chunk that has no sentence boundary to cut at.
    public static func filtered(_ text: String, limit: Int) -> String {
        var out = text

        // Order is load-bearing.

        // 0. Before everything: later rules would turn a tag's name into a spoken word.
        out = ToolMarkupStripper.strip(out).text
        // 1. Fenced code is exempt from every later rule.
        out = namingFencedCode(out)
        // 2. Links before URLs: the link text is the meaning.
        out = keepingLinkText(out)
        // 3. Before the symbol rules, so a short span splits like a word (`warmUp` -> "warm up").
        out = resolvingInlineCode(out)
        // 4. URLs before paths, or the path rule reduces a URL to its last segment.
        out = namingURLs(out)
        // 5. Paths before identifiers, so a UUID inside a path is still caught.
        out = namingPaths(out)
        out = removingIdentifiers(out)
        // 6. Markdown before symbols: `**` and `_` are markdown here and punctuation below.
        out = strippingMarkdown(out)
        out = speakingSymbols(out)
        // 7. Run-ons before units (`renderDrift 12-22ms` -> `render drift 12 to 22ms`).
        out = splittingRunOns(out)
        out = speakingNumbers(out)
        // 8. After run-ons: the filename must already be split into words.
        out = speakingFileExtensions(out)
        out = tidied(out, matchingCaseOf: text)

        // Never empty: `SpeechChunk.beat` is a bare "." that PocketTTS pads into a pause.
        if out.isEmpty { return text.trimmingCharacters(in: .whitespacesAndNewlines) }

        return clipped(out, to: limit)
    }

    // MARK: - Rules

    private static func namingFencedCode(_ text: String) -> String {
        replacing("```[\\s\\S]*?```", in: text, options: []) { _, _ in " \(fencedCodeSpoken) " }
    }

    /// Shared with `SpeechHoldBack`, which says it the moment a fence opens.
    public static let fencedCodeSpoken = "a code block."

    private static func keepingLinkText(_ text: String) -> String {
        var out = replacing("!\\[([^\\]]*)\\]\\([^)]*\\)", in: text) { match, source in
            group(1, of: match, in: source)
        }
        out = replacing("\\[([^\\]]*)\\]\\([^)]*\\)", in: out) { match, source in
            group(1, of: match, in: source)
        }
        return out
    }

    /// A short span is usually one identifier a person would say; longer is a command or signature.
    public static let maxSpokenInlineCode = 24

    private static func resolvingInlineCode(_ text: String) -> String {
        replacing("`([^`\\n]*)`", in: text) { match, source in
            let inner = group(1, of: match, in: source)
            return inner.count <= maxSpokenInlineCode ? inner : longInlineCodeSpoken
        }
    }

    /// Shared with `SpeechHoldBack`.
    public static let longInlineCodeSpoken = "some code"

    private static func namingURLs(_ text: String) -> String {
        replacing("https?://([^\\s/?#]*)[^\\s]*", in: text) { match, source in
            var host = group(1, of: match, in: source)
            if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
            return host.isEmpty ? "a link" : host
        }
    }

    /// Only unambiguous paths: rooted at `/`, `~/`, `./`, `../`, or with two or more separators, so "and/or" survives.
    private static func namingPaths(_ text: String) -> String {
        replacing("(?:~|\\.{1,2})?/[^\\s]*", in: text) { match, source in
            let raw = group(0, of: match, in: source)
            // Trailing sentence punctuation stays: "…/SpokenText.swift." keeps its full stop.
            let tail = raw.suffix(while: { ".,;:!?)".contains($0) })
            let path = String(raw.dropLast(tail.count))
            guard path.contains("/") else { return nil }
            let rooted = path.hasPrefix("/") || path.hasPrefix("~/")
                || path.hasPrefix("./") || path.hasPrefix("../")
            guard rooted || path.filter({ $0 == "/" }).count >= 2 else { return nil }
            let last = path.split(separator: "/").last.map(String.init) ?? ""
            return last + tail
        }
    }

    /// A bare hex run is dropped; 12+ characters with a digit, so hex-letter words ("deface", "added") survive.
    static let minimumDroppedHexRun = 12

    private static func removingIdentifiers(_ text: String) -> String {
        var out = replacing(
            "\\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\\b",
            in: text
        ) { _, _ in "that session" }

        // The joining character goes too, or "worktree-agent-<hex>" reads as "worktree agent dash".
        out = replacing("(?<=[0-9A-Za-z])[-_]([0-9a-f]{\(minimumDroppedHexRun),})(?![0-9A-Za-z])",
                        in: out) { match, source in
            isDroppableHex(group(1, of: match, in: source)) ? "" : nil
        }
        out = replacing("\\b([0-9a-f]{\(minimumDroppedHexRun),})\\b", in: out) { match, source in
            isDroppableHex(group(1, of: match, in: source)) ? "" : nil
        }
        return out
    }

    /// Requiring a digit keeps English words made of hex letters out.
    private static func isDroppableHex(_ run: String) -> Bool {
        run.contains(where: \.isNumber)
    }

    private static func strippingMarkdown(_ text: String) -> String {
        var out = text
        out = replacing("(?m)^[ \\t]*#{1,6}[ \\t]+", in: out, options: []) { _, _ in "" }
        out = replacing("(?m)^[ \\t]*>[ \\t]*", in: out, options: []) { _, _ in "" }
        out = replacing("(?m)^[ \\t]*(?:[-*+]|\\d+\\.)[ \\t]+", in: out, options: []) { _, _ in "" }
        // The leading guard stops `mcp__gbrain__put_page` from being read as bold text.
        out = replacing("\\*\\*([^*]+)\\*\\*", in: out) { m, s in group(1, of: m, in: s) }
        out = replacing("(?<![0-9A-Za-z_])__([^_]+)__(?![0-9A-Za-z_])", in: out) { m, s in
            group(1, of: m, in: s)
        }
        out = replacing("(?<![0-9A-Za-z*])\\*([^*\\n]+)\\*(?![0-9A-Za-z*])", in: out) { m, s in
            group(1, of: m, in: s)
        }
        out = replacing("(?<![0-9A-Za-z_])_([^_\\n]+)_(?![0-9A-Za-z_])", in: out) { m, s in
            group(1, of: m, in: s)
        }
        out = out.replacingOccurrences(of: "*", with: "")
        return out
    }

    private static func speakingSymbols(_ text: String) -> String {
        var out = text

        // Smart punctuation falls outside PocketTTS's SentencePiece vocabulary and degrades to byte pieces.
        for (from, to) in [("\u{2018}", "'"), ("\u{2019}", "'"),
                           ("\u{201C}", "\""), ("\u{201D}", "\"")] {
            out = out.replacingOccurrences(of: from, with: to)
        }

        // "—" is outside PocketTTS's vocabulary too; a comma is the same pause.
        out = replacing("\\s*[—–]\\s*", in: out, options: []) { _, _ in ", " }

        // Dropped here, not at the source: `CompletionAnnouncer.ellipsized` text is also read.
        out = out.replacingOccurrences(of: "…", with: "")

        out = replacing("\\s*(?:->|=>|→|⇒)\\s*", in: out, options: []) { _, _ in " to " }

        out = replacing("\\s*&&\\s*", in: out, options: []) { _, _ in " and " }
        out = replacing("\\s*\\|\\|\\s*", in: out, options: []) { _, _ in " or " }
        // Three or more pipes is a table row, not "or".
        let pipes = out.filter { $0 == "|" }.count
        out = replacing("\\s*\\|\\s*", in: out, options: []) { _, _ in pipes >= 3 ? ", " : " or " }

        out = replacing("#(\\d+)", in: out) { m, s in "number " + group(1, of: m, in: s) }

        out = replacing("(?<=\\s|^)--?(?=[A-Za-z])", in: out, options: []) { _, _ in "" }

        out = replacing("(?<=\\d)-(?=\\d)", in: out, options: []) { _, _ in " to " }

        // A hyphen between letters is left alone: every synthesiser already treats it as a word boundary.

        out = out.replacingOccurrences(of: "_", with: " ")

        out = replacing("[<>\\\\~^]", in: out, options: []) { _, _ in " " }
        out = replacing("\\s*&\\s*", in: out, options: []) { _, _ in " and " }

        return out
    }

    /// PascalCase keeps its case, lowerCamel is flattened, all-caps ("TTS", "README") is left alone.
    private static func splittingRunOns(_ text: String) -> String {
        replacing("[A-Za-z][A-Za-z0-9]*", in: text) { match, source in
            let token = group(0, of: match, in: source)
            guard token.contains(where: \.isLowercase),
                  token.contains(where: \.isUppercase) else { return nil }
            let pieces = split(camel: token)
            guard pieces.count > 1 else { return nil }
            guard let first = token.first else { return nil }
            return first.isLowercase
                ? pieces.map { $0.lowercased() }.joined(separator: " ")
                : pieces.joined(separator: " ")
        }
    }

    private static func split(camel token: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        let characters = Array(token)
        for (index, character) in characters.enumerated() {
            if index > 0 {
                let previous = characters[index - 1]
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                let lowerToUpper = (previous.isLowercase || previous.isNumber) && character.isUppercase
                let acronymToWord = previous.isUppercase && character.isUppercase
                    && (next?.isLowercase ?? false)
                if lowerToUpper || acronymToWord {
                    pieces.append(current)
                    current = ""
                }
            }
            current.append(character)
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    private static func speakingNumbers(_ text: String) -> String {
        var out = text

        out = replacing("\\b(\\d+(?:\\.\\d+)?)x\\b", in: out) { m, s in
            group(1, of: m, in: s) + " times"
        }

        // Bracket location labels ("[§3.3]", "[Eq. 3]", "[Fig. 5]") are said in words, at most once per sentence; others dropped.
        out = spokenLocations(out)

        // Longest alternative first, so "375ms" is not read as seconds.
        out = replacing("\\b(\\d+(?:\\.\\d+)?)\\s?(ms|ns|µs|us|kHz|Hz|MB|GB|KB|kB|TB|s)\\b",
                        in: out) { match, source in
            let value = group(1, of: match, in: source)
            let unit = group(2, of: match, in: source)
            // A bare "s" after four or more digits is a year ("the 1990s").
            if unit == "s", value.prefix(while: \.isNumber).count >= 4 { return nil }
            // A bare "Ns" followed by a word names a group ("1s bucket"), not a duration.
            if unit == "s" {
                let after = (source as NSString).substring(from: match.range.location + match.range.length)
                let rest = after.drop { $0 == " " }
                let word = rest.prefix { $0.isLetter }.lowercased()
                let durationFollowers: Set<String> = [
                    "to", "for", "of", "and", "or", "ago", "later", "per", "each", "on", "in", "at", "before", "after",
                    "until", "with", "from", "then", "faster", "slower", "longer", "shorter", "more", "less", "the",
                    "a", "an", "is", "was", "so", "but", "while", "when", "timeout", "delay", "wait", "left",
                ]
                if after.first == " ", !word.isEmpty, !durationFollowers.contains(word) { return nil }
            }
            guard let spoken = unitNames[unit] else { return nil }
            return "\(value) \(spoken)"
        }

        out = replacing("(\\d)\\s?%", in: out) { m, s in group(1, of: m, in: s) + " percent" }

        // Under a dollar reads as cents ("$0.05" -> "5 cents").
        out = replacing("\\$(\\d+(?:\\.\\d{1,2})?)", in: out) { match, source in
            let digits = group(1, of: match, in: source)
            guard let value = Double(digits) else { return nil }
            if value < 1 {
                let cents = Int((value * 100).rounded())
                return cents == 1 ? "1 cent" : "\(cents) cents"
            }
            return value == 1 && !digits.contains(".") ? "1 dollar" : "\(digits) dollars"
        }

        return out
    }

    public static func spokenLocations(_ text: String) -> String {
        guard text.contains("[") else { return text }
        let pattern = try! NSRegularExpression(pattern: #"\s*\[([^\[\]\n]{1,80})\]"#)
        let source = text as NSString
        var out = ""
        var cursor = 0
        var saidInSentence = false
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let before = source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            if before.contains(where: { ".!?".contains($0) }) { saidInSentence = false }
            out += before
            cursor = match.range.location + match.range.length
            let label = source.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            guard !saidInSentence, let words = locationWords(label) else { continue }
            out += " in " + words
            saidInSentence = true
        }
        out += source.substring(from: cursor)
        return out
    }

    static func locationWords(_ label: String) -> String? {
        let first = label.split(whereSeparator: { $0 == ";" || $0 == "," }).first.map(String.init) ?? label
        let trimmed = first.trimmingCharacters(in: .whitespaces)
        let rules: [(String, String)] = [
            (#"^§\s*([0-9][0-9.]*)"#, "section "), (#"^(?:Eq\.?|Equation)\s*\(?([0-9]+)\)?"#, "equation "),
            (#"^Table\s*([0-9A-Z]+)"#, "table "), (#"^(?:Fig\.?|Figure)\s*([0-9A-Z]+)"#, "figure "),
            (#"^(?:Sec\.?|Section)\s*([0-9][0-9.]*)"#, "section "), (#"^Appendix\s*([A-Z0-9.]+)"#, "appendix "),
        ]
        for (pattern, name) in rules {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                  let range = Range(match.range(at: 1), in: trimmed) else { continue }
            let value = String(trimmed[range]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return value.isEmpty ? nil : name + value
        }
        return nil
    }

    public static let unitNames: [String: String] = [
        "ms": "milliseconds", "ns": "nanoseconds", "µs": "microseconds",
        "us": "microseconds", "s": "seconds", "Hz": "hertz", "kHz": "kilohertz",
        "MB": "megabytes", "GB": "gigabytes", "KB": "kilobytes",
        "kB": "kilobytes", "TB": "terabytes",
    ]

    /// An allowlist, so "e.g.", "0.89" and "docs.anthropic.com" are untouched.
    private static let spokenExtensions = [
        "swift", "md", "json", "jsonl", "txt", "py", "js", "jsx", "ts", "tsx",
        "html", "css", "sh", "yml", "yaml", "toml", "lock", "plist", "log",
        "png", "jpg", "jpeg", "pdf", "xml", "rs", "go", "rb", "java", "kt",
        "cpp", "mlmodelc", "wav", "mp3", "csv",
    ]

    private static func speakingFileExtensions(_ text: String) -> String {
        let alternatives = spokenExtensions.joined(separator: "|")
        return replacing("(?<=[0-9A-Za-z])\\.(\(alternatives))\\b", in: text) { m, s in
            " dot " + group(1, of: m, in: s)
        }
    }

    private static func tidied(_ text: String, matchingCaseOf original: String) -> String {
        var out = text
        out = replacing("\\s+", in: out, options: []) { _, _ in " " }
        out = replacing("\\(\\s*\\)|\\[\\s*\\]|''|\"\"", in: out, options: []) { _, _ in "" }
        out = replacing("\\s+([,.;:!?])", in: out) { m, s in group(1, of: m, in: s) }
        // Punctuation left touching punctuation by a dropped clause.
        out = replacing("([,;:])\\s*([,.;:!?])", in: out) { m, s in group(2, of: m, in: s) }
        out = replacing("([.!?])\\1+", in: out) { m, s in group(1, of: m, in: s) }
        out = replacing("^[\\s,;:]+", in: out, options: []) { _, _ in "" }
        out = out.trimmingCharacters(in: .whitespaces)

        // Recapitalise only when the original began with an uppercase letter or a digit; a bullet or path root stays lower-case.
        let firstOfOriginal = original.trimmingCharacters(in: .whitespacesAndNewlines).first
        if let firstOfOriginal, firstOfOriginal.isUppercase || firstOfOriginal.isNumber,
           let first = out.first, first.isLowercase {
            out = String(first).uppercased() + out.dropFirst()
        }
        return out
    }

    /// Falls back to a word boundary. No "…": it is silent or a stumble depending on the engine.
    private static func clipped(_ text: String, to limit: Int) -> String {
        guard limit != .max, text.count > limit else { return text }
        let characters = Array(text)
        let window = characters.prefix(limit)

        var lastSentenceEnd: Int?
        for (index, character) in window.enumerated() where ".?!".contains(character) {
            let next = index + 1
            if next == characters.count || characters[next] == " " { lastSentenceEnd = next }
        }
        if let end = lastSentenceEnd {
            return String(characters[0..<end]).trimmingCharacters(in: .whitespaces)
        }

        guard let lastSpace = window.lastIndex(of: " ") else {
            return String(characters[0..<limit])
        }
        return String(characters[0..<lastSpace]).trimmingCharacters(in: .whitespaces) + "."
    }

    // MARK: - Regex plumbing

    /// Cached: these run on every chunk of every reply.
    private static let engines = EngineCache()

    private final class EngineCache: @unchecked Sendable {
        private var cache: [String: NSRegularExpression] = [:]
        private let lock = NSLock()

        func engine(_ pattern: String, _ options: NSRegularExpression.Options) -> NSRegularExpression? {
            let key = "\(options.rawValue)\u{0}\(pattern)"
            lock.lock()
            defer { lock.unlock() }
            if let cached = cache[key] { return cached }
            guard let made = try? NSRegularExpression(pattern: pattern, options: options) else {
                return nil
            }
            cache[key] = made
            return made
        }
    }

    /// Right to left so earlier ranges stay valid; a `nil` transform leaves the match alone.
    private static func replacing(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options = [.caseInsensitive],
        transform: (NSTextCheckingResult, String) -> String?
    ) -> String {
        guard let engine = engines.engine(pattern, options) else { return text }
        let whole = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = engine.matches(in: text, options: [], range: whole)
        guard !matches.isEmpty else { return text }

        var out = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: out) else { continue }
            guard let replacement = transform(match, text) else { continue }
            out.replaceSubrange(range, with: replacement)
        }
        return out
    }

    private static func group(_ index: Int, of match: NSTextCheckingResult, in source: String) -> String {
        guard index < match.numberOfRanges,
              let range = Range(match.range(at: index), in: source) else { return "" }
        return String(source[range])
    }
}

private extension String {
    func suffix(while predicate: (Character) -> Bool) -> String {
        String(reversed().prefix(while: predicate).reversed())
    }
}
