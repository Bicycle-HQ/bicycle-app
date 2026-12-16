import Foundation

/// Mechanical checks so the reviewer can spend its attention on the story; a blocking failure exits 1.
enum ScriptLint {
    static let bannedConnectives = ["however", "moreover", "furthermore", "additionally", "in conclusion"]
    static let adjectivalAuthority = ["robust", "seamless", "seamlessly", "powerful", "scalable", "cutting-edge",
                                      "revolutionary", "game-changing", "leverage", "unlock", "delve"]
    static let agendaOpeners = [#"\bin this video\b"#, #"\btoday we('| a)re going to\b"#, #"\bwe'll cover\b"#,
                                #"\bwelcome back\b"#, #"\blet's dive\b"#]
    static let antithesis = #"\b(it'?s|this is|that'?s) not (just|only|merely) [^.]{1,60}?,? (it'?s|but)\b"#
    static let describesScreen = #"\b(as you can see|on screen|here we see|this diagram shows)\b"#

    struct Report {
        let json: OrderedJSON
        let blockingFailure: Bool
    }

    static func run(script: [String: Any], wpmOverride: Double?) throws -> Report {
        guard let scenes = script["scenes"] as? [[String: Any]], !scenes.isEmpty else {
            throw NarratorError.badScript("script.json has no scenes")
        }
        let wpm = wpmOverride ?? number(script["wpm"]) ?? 150
        let target = number(script["target_seconds"]).flatMap { $0 == 0 ? nil : $0 }

        let narrations = scenes.map { $0["narration"] as? String ?? "" }
        let full = narrations.joined(separator: " ")
        let sents = sentences(full)
        let lens = sents.map { words($0).count }
        let mean = lens.isEmpty ? 0 : Double(lens.reduce(0, +)) / Double(lens.count)
        let deviation = lens.isEmpty ? 0
            : (lens.map { pow(Double($0) - mean, 2) }.reduce(0, +) / Double(lens.count)).squareRoot()
        let cv = mean > 0 ? deviation / mean : 0
        let totalWords = words(full).count
        let pauses = scenes.map { pauseAfter($0) }.reduce(0, +)
        let estSeconds = Double(totalWords) / wpm * 60 + pauses
        let low = full.lowercased()
        let ands = matches(#"\band\b"#, in: low).count
        let buts = matches(#"\bbut\b"#, in: low).count

        var checks: [OrderedJSON] = []
        var blockingFailure = false
        func check(_ name: String, _ ok: Bool, _ detail: OrderedJSON, blocking: Bool = true) {
            checks.append(.object([("check", .string(name)), ("pass", .bool(ok)),
                                   ("blocking", .bool(blocking)), ("detail", detail)]))
            if blocking && !ok { blockingFailure = true }
        }
        func strings(_ list: [String]) -> OrderedJSON { .array(list.map(OrderedJSON.string)) }

        if let target {
            check("runtime within 10% of target", abs(estSeconds - target) <= 0.1 * target,
                  .string(String(format: "estimated %.0fs at %.0f wpm vs target ", estSeconds, wpm)
                      + plain(script["target_seconds"]) + "s"))
        }
        let longOnes = zip(sents, lens).filter { $0.1 > 25 }.map(\.0)
        check("no sentence over 25 words", longOnes.isEmpty, strings(Array(longOnes.prefix(3))))
        check("sentence length CV >= 0.5", cv >= 0.5,
              .string(String(format: "mean %.1f words, CV %.2f", mean, cv)), blocking: false)
        let first = narrations[0].lowercased()
        let hits = agendaOpeners.filter { !matches($0, in: first).isEmpty }
        check("no agenda opener", hits.isEmpty, strings(hits))
        var found = bannedConnectives.filter { !matches(#"\b"# + $0 + #"\b"#, in: low).isEmpty }
        check("no However/Moreover/Furthermore", found.isEmpty, strings(found))
        found = adjectivalAuthority.filter {
            !matches(#"\b"# + NSRegularExpression.escapedPattern(for: $0) + #"\b"#, in: low).isEmpty
        }
        check("no adjectival authority words", found.isEmpty, strings(found), blocking: false)
        let antitheses = matches(antithesis, in: low).count
        check("no 'it's not just X, it's Y'", antitheses == 0, .int(antitheses))
        let digits = matches(#"[^\s]*[0-9%$&@/=<>+#][^\s]*"#, in: full)
        check("numbers and symbols written as spoken", digits.isEmpty, strings(Array(digits.prefix(8))))
        func ids(_ predicate: ([String: Any]) -> Bool) -> [OrderedJSON] {
            scenes.enumerated().filter { predicate($0.element) }.map { index, scene in
                scene["id"].map { OrderedJSON.from($0) } ?? .int(index + 1)
            }
        }
        let noVisual = ids { !truthy($0["visual"]) }
        check("every scene names its visual", noVisual.isEmpty, .array(noVisual))
        let noJob = ids { !truthy($0["key_message"]) }
        check("every scene has one key_message", noJob.isEmpty, .array(noJob))
        let describes = ids { !matches(describesScreen, in: ($0["narration"] as? String ?? "").lowercased()).isEmpty }
        check("narration does not describe the screen", describes.isEmpty, .array(describes), blocking: false)

        let report = OrderedJSON.object([
            ("total_words", .int(totalWords)),
            ("estimated_seconds", .double(rounded(estSeconds, 1))),
            // Python's statistics.mean returns an int when the mean of ints is whole.
            ("sentence_mean_words", mean == mean.rounded() ? .int(Int(mean)) : .double(rounded(mean, 1))),
            ("sentence_cv", .double(rounded(cv, 2))),
            ("narrative_index", ands > 0 ? .double(rounded(Double(buts) / Double(ands) * 100, 1)) : .null),
            ("narrative_index_note", .string("but/and x 100; 20+ is strong. A signal, not a target.")),
            ("checks", .array(checks)),
        ])
        return Report(json: report, blockingFailure: blockingFailure)
    }

    /// Pieces with no word character are dropped.
    static func sentences(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let splitter = try? NSRegularExpression(pattern: #"(?<=[.!?])\s+"#) else { return [trimmed] }
        let ns = trimmed as NSString
        var parts: [String] = []
        var start = 0
        for match in splitter.matches(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
            parts.append(ns.substring(with: NSRange(location: start, length: match.range.location - start)))
            start = match.range.location + match.range.length
        }
        parts.append(ns.substring(from: start))
        return parts.filter { !matches(#"\w"#, in: $0).isEmpty }
    }

    static func words(_ text: String) -> [String] { matches(#"[A-Za-z0-9']+"#, in: text) }

    static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }

    static func pauseAfter(_ scene: [String: Any]) -> Double {
        number(scene["pause_after"]) ?? 0.4
    }

    static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID(): return number.doubleValue
        case let text as String: return Double(text.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    private static func truthy(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull: return false
        case let text as String: return !text.isEmpty
        case let list as [Any]: return !list.isEmpty
        case let map as [String: Any]: return !map.isEmpty
        case let number as NSNumber: return number.doubleValue != 0
        default: return true
        }
    }

    /// As Python's `str()` prints a number from json.load.
    private static func plain(_ value: Any?) -> String {
        if let number = value as? NSNumber {
            return CFNumberIsFloatType(number) ? OrderedJSON.double(number.doubleValue).printed()
                : String(number.intValue)
        }
        return value.map { "\($0)" } ?? ""
    }
}
