import Foundation

/// Deterministic pass before TTS: a reply reciting three or more items is spoken as its gist with the
/// items sent to an island, and clauses that announce undone work ("let me trace…") are removed.
public struct SpokenShape: Equatable, Sendable {
    public var spoken: String
    /// `nil` unless the reply was a list.
    public var islandItems: [String]?

    public init(spoken: String, islandItems: [String]? = nil) {
        self.spoken = spoken
        self.islandItems = islandItems
    }

    /// Fewer items is ordinary prose ("the parser and the planner").
    public static let minimumItems = 3

    public static func shape(_ reply: String) -> SpokenShape {
        let text = strippingPromises(reply)
        if let recital = recitedList(in: text) {
            return SpokenShape(spoken: recital.gist, islandItems: recital.items)
        }
        return SpokenShape(spoken: text, islandItems: nil)
    }
}

// MARK: - Promise phrases

extension SpokenShape {

    /// Counts only at sentence start or after "so / and / but / then", so "If you want, I'll look into it." is left alone.
    static let promisePattern = #"(?i)(?:^|[\s,;—-]*\b(?:so|and|but|then)\s+)"#
        + #"(?:let me|i['’]ll|i will|i['’]m going to|i am going to|i['’]m gonna)\s+"#
        + #"(?:(?:go ahead and|quickly|just|now|first)\s+)*"#
        + #"(?:look|trace|check|dispatch|draw|sketch|send|find|search|dig|investigate|pull|read|run|start|kick|put|open|grep|verify|hand|pass|map|explore|take a look|have a look)\b"#

    /// Includes a claim that a picture is going up.
    public static func containsPromise(_ reply: String) -> Bool {
        reply.components(separatedBy: "\n").contains { line in
            sentences(in: line).contains { firstMatch(promisePattern, in: $0) != nil || claimsPicture($0) }
        }
    }

    /// A placing verb together with a place or picture word.
    static let pictureClaimVerb = #"(?i)\b(?:going up|goes up|go up|coming up|is coming|on its way|is up now|are up now|"#
        + #"i['’]ll (?:put|draw|sketch|add|show)|i will (?:put|draw|sketch|add|show)|"#
        + #"i['’]m (?:putting|drawing|sketching|adding)|i am (?:putting|drawing|sketching|adding)|"#
        + #"i['’]ve (?:put|drawn|sketched|added)|i (?:drew|sketched)|let me (?:draw|sketch|put|show))\b"#
    static let pictureClaimPlace = #"(?i)\b(?:island|whiteboard|board|picture|drawing|diagram|sketch)\b"#

    public static func claimsPicture(_ sentence: String) -> Bool {
        firstMatch(pictureClaimVerb, in: sentence) != nil && firstMatch(pictureClaimPlace, in: sentence) != nil
    }

    /// A reply with none comes back exactly as given.
    public static func strippingPromises(_ reply: String) -> String {
        var changed = false
        let lines = reply.components(separatedBy: "\n").compactMap { line -> String? in
            let parts = sentences(in: line)
            guard parts.contains(where: { firstMatch(promisePattern, in: $0) != nil }) else { return line }
            changed = true
            let kept = parts.compactMap(strippingPromise)
            return kept.isEmpty ? nil : kept.joined(separator: " ")
        }
        guard changed else { return reply }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `nil` when nothing else was said in the sentence.
    private static func strippingPromise(_ sentence: String) -> String? {
        guard let match = firstMatch(promisePattern, in: sentence) else { return sentence }
        let head = (sentence as NSString).substring(to: match.range.location)
        let kept = head.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;:—-")))
        guard kept.contains(where: \.isLetter) else { return nil }
        return terminated(kept)
    }
}

// MARK: - Recited lists

extension SpokenShape {

    public struct Recital: Equatable {
        public var gist: String
        public var items: [String]
    }

    private struct Split {
        var prefix: String
        var items: [String]
        var suffix: String
    }

    public static func recitedList(in text: String) -> Recital? {
        let finders: [(String) -> Split?] = [
            { markerList($0, pattern: #"\((\d{1,2})\)\s*"#, lastItemEndsAtLine: false, value: numeral) },
            { markerList($0, pattern: #"(?m)^[ \t]*(\d{1,2})[.)]\s+"#, lastItemEndsAtLine: true, value: numeral) },
            { markerList($0, pattern: clauseStart + #"(first(?:ly)?|second(?:ly)?|third(?:ly)?|fourth(?:ly)?|fifth(?:ly)?|sixth|finally|lastly)\b[,:]?\s*"#,
                         lastItemEndsAtLine: false, value: ordinal) },
            { markerList($0, pattern: clauseStart + #"(one|two|three|four|five|six|seven)\b[,:]\s*"#,
                         lastItemEndsAtLine: false, value: cardinal) },
            colonList,
            alsoList,
        ]
        for find in finders {
            guard let split = find(text) else { continue }
            let items = split.items.map(cleanedItem)
            guard items.count >= minimumItems, items.allSatisfy({ !$0.isEmpty }) else { continue }
            return Recital(gist: gist(prefix: split.prefix, count: items.count, suffix: split.suffix), items: items)
        }
        return nil
    }

    /// A spoken marker ("first", "two,") counts only where a clause begins.
    private static let clauseStart = #"(?i)(?:^|(?<=[.!?;:,…]\s)|(?<=\band\s))"#

    private static func numeral(_ word: String, _ expected: Int) -> Int? { Int(word) }

    private static func ordinal(_ word: String, _ expected: Int) -> Int? {
        let lower = word.lowercased()
        if lower == "finally" || lower == "lastly" { return expected >= minimumItems ? expected : nil }
        let order = ["first", "second", "third", "fourth", "fifth", "sixth"]
        return order.firstIndex { lower.hasPrefix($0) }.map { $0 + 1 }
    }

    private static func cardinal(_ word: String, _ expected: Int) -> Int? {
        let order = ["one", "two", "three", "four", "five", "six", "seven"]
        return order.firstIndex(of: word.lowercased()).map { $0 + 1 }
    }

    /// Markers numbered 1, 2, 3… in order. The last item runs to the end of its sentence (or line).
    private static func markerList(_ text: String, pattern: String, lastItemEndsAtLine: Bool,
                                   value: (String, Int) -> Int?) -> Split? {
        let ns = text as NSString
        var run: [NSTextCheckingResult] = []
        for match in allMatches(pattern, in: text) {
            let word = ns.substring(with: match.range(at: 1))
            let expected = run.count + 1
            if value(word, expected) == expected {
                run.append(match)
            } else if run.count < minimumItems {
                run = value(word, 1) == 1 ? [match] : []
            } else {
                break
            }
        }
        guard run.count >= minimumItems, let first = run.first, let last = run.last else { return nil }

        var items: [String] = []
        for (index, match) in run.dropLast().enumerated() {
            let start = match.range.location + match.range.length
            items.append(ns.substring(with: NSRange(location: start, length: run[index + 1].range.location - start)))
        }
        let lastStart = last.range.location + last.range.length
        let end = lastItemEndsAtLine ? lineEnd(in: ns, from: lastStart) : sentenceEnd(in: ns, from: lastStart)
        items.append(ns.substring(with: NSRange(location: lastStart, length: end - lastStart)))
        return Split(prefix: ns.substring(to: first.range.location), items: items, suffix: ns.substring(from: end))
    }

    /// "There are four things: A, B, C and D."
    private static func colonList(_ text: String) -> Split? {
        let ns = text as NSString
        guard let colon = firstMatch(#":\s"#, in: text) else { return nil }
        let start = colon.range.location + colon.range.length
        let end = sentenceEnd(in: ns, from: start)
        var parts = ns.substring(with: NSRange(location: start, length: end - start))
            .components(separatedBy: CharacterSet(charactersIn: ",;"))
        guard parts.count >= 2, let tail = parts.last else { return nil }
        let joined = tail.trimmingCharacters(in: .whitespaces)
        if firstMatch(#"(?i)^(and|or)\s"#, in: joined) == nil,
           let joiner = allMatches(#"(?i)\s(and|or)\s"#, in: joined).last {
            let js = joined as NSString
            parts.removeLast()
            parts.append(js.substring(to: joiner.range.location))
            parts.append(js.substring(from: joiner.range.location + joiner.range.length))
        }
        // Longer pieces are clauses of prose, not items.
        let maxWords = 12
        guard parts.allSatisfy({ $0.split(separator: " ").count <= maxWords }) else { return nil }
        return Split(prefix: ns.substring(to: colon.range.location), items: parts, suffix: ns.substring(from: end))
    }

    /// "A. Also, B. Also, C."
    private static func alsoList(_ text: String) -> Split? {
        let all = sentences(in: text)
        let also = #"(?i)^also\b[,:]?\s*"#
        for index in all.indices.dropLast() {
            var end = index + 1
            while end < all.count, firstMatch(also, in: all[end]) != nil { end += 1 }
            guard end - index >= minimumItems else { continue }
            let items = [all[index]] + all[(index + 1)..<end].map { sentence in
                let marker = firstMatch(also, in: sentence)?.range.length ?? 0
                return (sentence as NSString).substring(from: marker)
            }
            return Split(prefix: all[..<index].joined(separator: " "),
                         items: items,
                         suffix: all[end...].joined(separator: " "))
        }
        return nil
    }

    /// With nothing before the list, a count.
    private static func gist(prefix: String, count: Int, suffix: String) -> String {
        var head = prefix.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:—-")))
        head = head.isEmpty ? "There are \(countWord(count)) parts to this." : terminated(head)
        head = head.prefix(1).uppercased() + head.dropFirst()
        let tail = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        return tail.isEmpty ? head : head + " " + tail
    }

    private static func cleanedItem(_ raw: String) -> String {
        let edge = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:."))
        var item = raw.trimmingCharacters(in: edge)
        for pattern in [#"(?i)\s+(and|or)$"#, #"(?i)^(and|or)\s+"#] {
            if let match = firstMatch(pattern, in: item) {
                item = (item as NSString).replacingCharacters(in: match.range, with: "")
            }
        }
        return item.trimmingCharacters(in: edge)
    }

    private static func countWord(_ count: Int) -> String {
        let words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        return count < words.count ? words[count] : String(count)
    }
}

// MARK: - Text helpers

extension SpokenShape {

    public static func sentences(in text: String) -> [String] {
        let ns = text as NSString
        var result: [String] = []
        var start = 0
        for match in allMatches(#"(?<=[.!?…])\s+"#, in: text) {
            result.append(ns.substring(with: NSRange(location: start, length: match.range.location - start)))
            start = match.range.location + match.range.length
        }
        result.append(ns.substring(from: start))
        return result.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func terminated(_ text: String) -> String {
        guard let last = text.last, !".!?…".contains(last) else { return text }
        return text + "."
    }

    private static func sentenceEnd(in ns: NSString, from location: Int) -> Int {
        let range = NSRange(location: location, length: ns.length - location)
        guard let match = try? NSRegularExpression(pattern: #"[.!?](?=\s|$)"#)
            .firstMatch(in: ns as String, range: range) else { return ns.length }
        return match.range.location + match.range.length
    }

    private static func lineEnd(in ns: NSString, from location: Int) -> Int {
        let found = ns.range(of: "\n", range: NSRange(location: location, length: ns.length - location))
        return found.location == NSNotFound ? ns.length : found.location
    }

    private static func allMatches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    private static func firstMatch(_ pattern: String, in text: String) -> NSTextCheckingResult? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }
}
