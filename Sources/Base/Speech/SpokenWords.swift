import Foundation

/// Words as the speaker says them, and whether a heard word is one of them.
public enum SpokenWords {

    /// Words as they sound when spoken: lowercased, contractions in full ("I'm" -> "i", "am"), numbers and digit strings written as spoken words.
    public static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .flatMap { expanded(String($0)) }
            .flatMap { runs($0) }
    }

    /// A contraction as its spoken words; any other apostrophe keeps the head.
    private static func expanded(_ token: String) -> [String] {
        if let whole = irregular[token] { return whole }
        let parts = token.split(separator: "'").map(String.init)
        guard let head = parts.first else { return [] }
        guard parts.count == 2, let tail = suffixes[parts[1]] else { return [head] }
        return parts[1] == "t" ? [String(head.dropLast()), tail] : [head, tail]
    }

    private static let irregular = ["can't": ["can", "not"], "won't": ["will", "not"], "ain't": ["is", "not"]]
    private static let suffixes = ["m": "am", "re": "are", "ve": "have", "ll": "will", "d": "would", "s": "is", "t": "not"]

    /// A heard word matches a spoken one: equal, a 3+ letter prefix of it (partials cut mid-word), or the same sound key.
    public static func alike(_ heard: String, _ spoken: String) -> Bool {
        heard == spoken || soundKey(heard) == soundKey(spoken)
            || (min(heard.count, spoken.count) >= 3 && (spoken.hasPrefix(heard) || heard.hasPrefix(spoken)))
    }

    private static let speller: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .spellOut
        return formatter
    }()

    /// Letter runs stay; digit runs become words ("v2" -> "v", "two").
    private static func runs(_ token: String) -> [String] {
        var result: [String] = []
        var current = ""
        func flush() {
            if let first = current.first { result += first.isNumber ? spell(current) : [current] }
            current = ""
        }
        for character in token {
            if let last = current.last, last.isNumber != character.isNumber { flush() }
            current.append(character)
        }
        flush()
        return result
    }

    /// Up to four digits read as a number; longer or zero-led strings read digit by digit.
    private static func spell(_ digits: String) -> [String] {
        let asNumber = digits.count <= 4 && (digits == "0" || !digits.hasPrefix("0")) ? Int(digits) : nil
        let spelled = asNumber.flatMap { speller.string(from: NSNumber(value: $0)) }
        let parts = spelled.map { [$0] } ?? digits.compactMap { speller.string(from: NSNumber(value: $0.wholeNumberValue ?? 0)) }
        return parts.flatMap { $0.split { !$0.isLetter }.map(String.init) }
    }

    /// The word respelled by sound: leading h before a vowel silent, ph/ck/c/q/x/z/wh/kn and Greek ch (chrome, chasm) folded, plural s and silent final e dropped, doubles merged.
    private static func soundKey(_ word: String) -> String {
        var key = word
        if key.count > 1, key.hasPrefix("h"), "aeiouy".contains(key[key.index(after: key.startIndex)]) { key.removeFirst() }
        if key.count > 3, key.hasSuffix("s"), !key.hasSuffix("ss") { key.removeLast() }
        if key.count > 3, key.hasSuffix("e") { key.removeLast() }
        for (from, to) in [("ph", "f"), ("ck", "k"), ("wh", "w"), ("kn", "n"), ("wr", "r"), ("x", "ks"), ("q", "k"), ("z", "s")] {
            key = key.replacingOccurrences(of: from, with: to)
        }
        key = key.replacingOccurrences(of: "^ch(?=r|asm)", with: "k", options: .regularExpression)
        let chars = Array(key)
        var result = ""
        for (i, c) in chars.enumerated() {
            let soft = i + 1 < chars.count && "eiy".contains(chars[i + 1])
            let mapped: Character = c == "c" ? (soft ? "s" : "k") : c
            if mapped != result.last { result.append(mapped) }
        }
        return result
    }
}
