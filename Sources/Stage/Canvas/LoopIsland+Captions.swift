import Foundation
import Base

// A walk step reads its captions from the island, so the voice says what is on screen.

extension LoopIsland {

    /// The failing frame carries the failure sentence after its caption. `nil` when a named frame is not written yet.
    public static func frameCaptions(ofLoop id: String, in document: String) -> [String]? {
        var lines: [String: String] = [:]
        for raw in document.split(separator: "\n") {
            let line = String(raw)
            if let statement = OpenUILang.statementID(of: line), lines[statement] == nil { lines[statement] = line }
        }
        guard let loop = lines[id], let loopArgs = callArguments(loop, callee: "Loop"), loopArgs.count >= 3 else {
            return nil
        }
        // A list statement referenced by name, or a list item naming a list, resolves as openui-lang resolves it.
        let frameIDs = resolvedIDs(loopArgs[2], lines: lines)
        guard !frameIDs.isEmpty else { return nil }
        var captions: [String] = []
        for frameID in frameIDs {
            guard let line = lines[frameID], let args = callArguments(line, callee: "Frame"),
                  let first = args.first, let caption = stringLiteral(first) else { return nil }
            captions.append(caption.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if loopArgs.count >= 5, let failsAt = Int(loopArgs[3].trimmingCharacters(in: .whitespaces)),
           captions.indices.contains(failsAt - 1),
           let failure = stringLiteral(loopArgs[4])?.trimmingCharacters(in: .whitespacesAndNewlines),
           !failure.isEmpty, !captions[failsAt - 1].contains(failure) {
            let caption = captions[failsAt - 1]
            captions[failsAt - 1] = caption.isEmpty ? failure
                : caption + (caption.hasSuffix(".") ? " " : ". ") + failure
        }
        return captions
    }

    /// Each caption followed by its frame's readout, e.g. "queue: B, C · visited: A" -> "Queue: B, C. Visited: A."
    public static func frameCaptionsWithReadouts(ofLoop id: String, in document: String) -> [String]? {
        guard let captions = frameCaptions(ofLoop: id, in: document) else { return nil }
        var lines: [String: String] = [:]
        for raw in document.split(separator: "\n") {
            let line = String(raw)
            if let statement = OpenUILang.statementID(of: line), lines[statement] == nil { lines[statement] = line }
        }
        guard let loop = lines[id], let loopArgs = callArguments(loop, callee: "Loop"), loopArgs.count >= 3 else {
            return captions
        }
        let frameIDs = resolvedIDs(loopArgs[2], lines: lines)
        guard frameIDs.count == captions.count else { return captions }
        let readouts = frameIDs.map { frameID -> String? in
            guard let line = lines[frameID], let args = callArguments(line, callee: "Frame"), args.count >= 4 else {
                return nil
            }
            return stringLiteral(args[3])
        }
        // The value last said or captioned per readout label, so a heard value is not said again.
        var heard: [String: String] = [:]
        return captions.indices.map { index in
            let caption = captions[index]
            guard !caption.isEmpty, let raw = readouts[index] else { return caption }
            let readout = spokenReadout(raw, besides: caption, heard: &heard,
                                        previousCaption: index > 0 ? captions[index - 1] : "",
                                        atStart: index == 0)
            guard !readout.isEmpty else { return caption }
            return caption + (caption.hasSuffix(".") || caption.hasSuffix("?") || caption.hasSuffix("!") ? " " : ". ")
                + readout
        }
    }

    /// A readout part is said only when it is set, the caption does not give it, and the listener
    /// has not heard it. List values skip the caption checks.
    static func spokenReadout(_ readout: String, besides caption: String, heard: inout [String: String],
                              previousCaption: String = "", atStart: Bool = false) -> String {
        func parts(_ text: String) -> [String] {
            text.split(whereSeparator: { "·|;".contains($0) })
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        func normalized(_ text: String) -> String {
            text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        var kept: [String] = []
        let all = parts(readout)
        // An unlabelled part whose only number is 0 ("try 0") is not said, nor a "not yet" part on the first frame or beside it.
        let unstarted = all.contains { readoutLabel($0) == nil && isZeroCount($0) }
        for part in all {
            let value = readoutValue(part)
            let label = readoutLabel(part)
            let key = normalized(label ?? part)
            let notStarted = label == nil
                && (isZeroCount(part) || ((atStart || unstarted) && isNotYetState(part)))
            guard !isBlankOrZero(value), !notStarted else {
                heard[key] = nil
                continue
            }
            let had = heard[key]
            heard[key] = normalized(value)
            if statesValue(value, in: caption) || had == normalized(value) { continue }
            if isSingleValue(value) {
                if givesValue(value, label: label, in: caption) { continue }
                if label == nil, statesValue(value, in: previousCaption) { continue }
            }
            kept.append(part)
        }
        return kept.map { part in
            let sentence = part.prefix(1).uppercased() + part.dropFirst()
            return sentence.hasSuffix(".") ? sentence : sentence + "."
        }.joined(separator: " ")
    }

    static func readoutLabel(_ part: String) -> String? {
        guard let colon = part.firstIndex(of: ":") else { return nil }
        let label = part[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? nil : label
    }

    static func isSingleValue(_ value: String) -> Bool {
        guard !value.contains(",") else { return false }
        let words = value.split(whereSeparator: \.isWhitespace)
        switch words.count {
        case 1: return true
        case 2: return Double(words[0]) != nil && Double(words[1]) == nil
        default: return false
        }
    }

    /// The caption names the label and states the number (numeral, number word, or ordinal for a bare number).
    static func givesValue(_ value: String, label: String?, in caption: String) -> Bool {
        guard let label, !caption.isEmpty else { return false }
        let words = value.split(whereSeparator: \.isWhitespace).map { String($0).lowercased() }
        guard let first = words.first, let number = Double(first) else { return false }
        let cardinals = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                         "eleven", "twelve"]
        let ordinals = ["zeroth", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth",
                        "ninth", "tenth", "eleventh", "twelfth"]
        let whole = number == number.rounded() && number >= 0 && number < Double(cardinals.count) ? Int(number) : nil
        func isNumber(_ word: String) -> Bool {
            if let written = Double(word), written == number { return true }
            return whole.map { cardinals[$0] == word } ?? false
        }
        // Label and number must be in one clause; ". " ends a clause so "1.5" stays one number.
        let clauses = caption.replacingOccurrences(of: ". ", with: ";")
            .split(whereSeparator: { ",;:?!".contains($0) }).map(String.init)
        return clauses.contains { clause in
            guard namesLabel(label, in: clause) else { return false }
            let said = clause.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == ".") })
                .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
                .filter { !$0.isEmpty }
            if words.count == 2 {
                let unit = stem(words[1])
                return said.contains(where: isNumber) && said.contains { stem($0) == unit }
            }
            if said.contains(where: isNumber) { return true }
            // An ordinal right after a number is a unit ("waits 1 second"), not a position.
            guard let whole else { return false }
            return said.indices.contains { index in
                said[index] == ordinals[whole]
                    && (index == 0 || (Double(said[index - 1]) == nil && !cardinals.contains(said[index - 1])))
            }
        }
    }

    static func namesLabel(_ label: String, in caption: String) -> Bool {
        let skipped: Set<String> = ["the", "and", "for", "per"]
        let wanted = label.split(whereSeparator: { !$0.isLetter }).map { String($0).lowercased() }
            .filter { $0.count >= 3 && !skipped.contains($0) }.map(stem)
        guard !wanted.isEmpty else { return false }
        let said = Set(caption.split(whereSeparator: { !$0.isLetter }).map { stem(String($0).lowercased()) })
        return wanted.contains { said.contains($0) }
    }

    static func stem(_ word: String) -> String {
        guard word.count > 3, word.allSatisfy(\.isLetter) else { return word }
        var w = word
        if w.hasSuffix("ies") || w.hasSuffix("ied") {
            return String(w.dropLast(3)) + "y"
        }
        if w.hasSuffix("s"), !w.hasSuffix("ss") {
            w.removeLast()
        } else if w.count > 4, w.hasSuffix("ed") {
            w.removeLast(2)
            if let last = w.last, w.dropLast().last == last, !"aeioulsz".contains(last) { w.removeLast() }
        } else if w.count > 5, w.hasSuffix("ing") {
            w.removeLast(3)
            if let last = w.last, w.dropLast().last == last, !"aeioulsz".contains(last) { w.removeLast() }
        }
        return w
    }

    static func readoutValue(_ part: String) -> String {
        guard let colon = part.firstIndex(of: ":") else { return part }
        return part[part.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isZeroCount(_ part: String) -> Bool {
        guard !part.contains(",") else { return false }
        let numbers = part.split(whereSeparator: { $0.isWhitespace })
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .compactMap { Double($0) }
        return numbers.count == 1 && numbers[0] == 0
    }

    static func isNotYetState(_ part: String) -> Bool {
        guard let first = part.split(whereSeparator: \.isWhitespace).first else { return false }
        let word = first.lowercased().trimmingCharacters(in: .punctuationCharacters)
        return ["not", "no", "none", "nothing", "never"].contains(word)
    }

    static func isBlankOrZero(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if trimmed.isEmpty { return true }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard let first = words.first, let number = Double(first), number == 0 else { return false }
        return words.count <= 2
    }

    /// A one-letter name matches only in the same case, so "a" is not the node "A".
    static func statesValue(_ value: String, in caption: String) -> Bool {
        func tokens(_ text: String) -> [String] {
            text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == ".") })
                .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
                .filter { !$0.isEmpty }
        }
        let wanted = tokens(value)
        guard !wanted.isEmpty, !caption.isEmpty else { return false }
        let said = tokens(caption)
        let saidStems = Set(said.map { stem($0.lowercased()) })
        let saidExact = Set(said)
        return wanted.allSatisfy { token in
            token.count == 1 && token.first?.isLetter == true ? saidExact.contains(token)
                : saidStems.contains(stem(token.lowercased()))
        }
    }

    static func callArguments(_ line: String, callee: String) -> [String]? {
        guard let equals = line.firstIndex(of: "=") else { return nil }
        let rhs = line[line.index(after: equals)...].drop { $0.isWhitespace }
        guard rhs.hasPrefix(callee + "(") else { return nil }
        var args: [String] = []
        var current = ""
        var depth = 0
        var inString = false
        var escaped = false
        for character in rhs.dropFirst(callee.count + 1) {
            if inString {
                current.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                continue
            }
            switch character {
            case "\"":
                inString = true
                current.append(character)
            case "(", "[", "{":
                depth += 1
                current.append(character)
            case ")" where depth == 0:
                if !current.trimmingCharacters(in: .whitespaces).isEmpty || !args.isEmpty {
                    args.append(current.trimmingCharacters(in: .whitespaces))
                }
                return args
            case ")", "]", "}":
                depth -= 1
                current.append(character)
            case "," where depth == 0:
                args.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            default:
                current.append(character)
            }
        }
        return nil
    }

    /// Each statement is followed once, so a reference loop ends.
    static func resolvedIDs(_ argument: String, lines: [String: String]) -> [String] {
        var seen: Set<String> = []
        func listText(of id: String) -> String? {
            guard let line = lines[id], let equals = line.firstIndex(of: "=") else { return nil }
            let rhs = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            return rhs.hasPrefix("[") || isIdentifier(rhs) ? rhs : nil
        }
        func expand(_ text: String) -> [String] {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if isIdentifier(trimmed) {
                guard seen.insert(trimmed).inserted, let target = listText(of: trimmed) else { return [] }
                return expand(target)
            }
            return bracketedIDs(trimmed).flatMap { id -> [String] in
                guard let target = listText(of: id) else { return [id] }
                guard seen.insert(id).inserted else { return [] }
                return expand(target)
            }
        }
        return expand(argument)
    }

    static func isIdentifier(_ text: String) -> Bool {
        guard let first = text.first, first.isLetter || first == "_" else { return false }
        return text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    static func bracketedIDs(_ argument: String) -> [String] {
        let trimmed = argument.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return [] }
        return trimmed.dropFirst().dropLast().split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } }
    }

    static func stringLiteral(_ argument: String) -> String? {
        let trimmed = argument.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2,
              let data = "[\(trimmed)]".data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data) as? [String] else { return nil }
        return decoded.first
    }
}
