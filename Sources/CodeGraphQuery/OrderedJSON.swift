import Foundation

/// Keeps document key order: tsconfig `paths` are tried in that order.
indirect enum OrderedJSON {
    case object([(String, OrderedJSON)])
    case array([OrderedJSON])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    subscript(_ key: String) -> OrderedJSON? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.last(where: { $0.0 == key })?.1
    }

    /// Python dict semantics: first-seen order, last value.
    var orderedPairs: [(String, OrderedJSON)] {
        guard case .object(let pairs) = self else { return [] }
        var order: [String] = []
        var last: [String: OrderedJSON] = [:]
        for (k, v) in pairs {
            if last[k] == nil { order.append(k) }
            last[k] = v
        }
        return order.map { ($0, last[$0]!) }
    }

    var string: String? { if case .string(let s) = self { return s }; return nil }

    static func parse(_ text: String) -> OrderedJSON? {
        var parser = Parser(scalars: Array(text.unicodeScalars))
        parser.skipSpace()
        guard let value = parser.value() else { return nil }
        parser.skipSpace()
        return parser.at == parser.scalars.count ? value : nil
    }

    static func parseJSONC(_ text: String) -> OrderedJSON? {
        if let value = parse(text) { return value }
        let chars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        let n = chars.count
        func startsWith(_ s: String, _ at: Int) -> Bool {
            let p = Array(s.unicodeScalars)
            return at + p.count <= n && Array(chars[at..<at + p.count]) == p
        }
        while i < n {
            let c = chars[i]
            if c == "\"" {
                var j = i + 1
                while j < n && chars[j] != "\"" { j += chars[j] == "\\" ? 2 : 1 }
                out.append(contentsOf: chars[i..<min(j + 1, n)])
                i = j + 1
            } else if startsWith("//", i) {
                var k = i
                while k < n && chars[k] != "\n" { k += 1 }
                i = k < n ? k : n
            } else if startsWith("/*", i) {
                var k = i + 2
                while k < n && !startsWith("*/", k) { k += 1 }
                i = k >= n ? n : k + 2
            } else {
                out.append(c)
                i += 1
            }
        }
        let stripped = String(out)
        guard let regex = try? NSRegularExpression(pattern: #",(\s*[}\]])"#) else { return nil }
        let cleaned = regex.stringByReplacingMatches(in: stripped, range: NSRange(stripped.startIndex..., in: stripped),
                                                     withTemplate: "$1")
        return parse(cleaned)
    }

    private struct Parser {
        let scalars: [Unicode.Scalar]
        var at = 0

        mutating func skipSpace() {
            while at < scalars.count, [" ", "\t", "\n", "\r"].contains(scalars[at]) { at += 1 }
        }

        mutating func value() -> OrderedJSON? {
            skipSpace()
            guard at < scalars.count else { return nil }
            switch scalars[at] {
            case "{": return object()
            case "[": return array()
            case "\"": return string().map { .string($0) }
            case "t": return literal("true", .bool(true))
            case "f": return literal("false", .bool(false))
            case "n": return literal("null", .null)
            case "N": return literal("NaN", .number(.nan))
            case "I": return literal("Infinity", .number(.infinity))
            default: return number()
            }
        }

        mutating func literal(_ word: String, _ value: OrderedJSON) -> OrderedJSON? {
            let w = Array(word.unicodeScalars)
            guard at + w.count <= scalars.count, Array(scalars[at..<at + w.count]) == w else { return nil }
            at += w.count
            return value
        }

        mutating func number() -> OrderedJSON? {
            let start = at
            while at < scalars.count, "+-0123456789.eE".unicodeScalars.contains(scalars[at]) { at += 1 }
            let text = String(String.UnicodeScalarView(scalars[start..<at]))
            if text == "-", literal("Infinity", .null) != nil { return .number(-.infinity) }
            guard let d = Double(text) else { return nil }
            return .number(d)
        }

        mutating func string() -> String? {
            guard scalars[at] == "\"" else { return nil }
            at += 1
            var out = String.UnicodeScalarView()
            while at < scalars.count {
                let c = scalars[at]
                if c == "\"" { at += 1; return String(out) }
                if c == "\\" {
                    at += 1
                    guard at < scalars.count else { return nil }
                    let e = scalars[at]
                    at += 1
                    switch e {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "/": out.append("/")
                    case "b": out.append("\u{8}")
                    case "f": out.append("\u{c}")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "u":
                        guard var code = hex4() else { return nil }
                        if (0xD800..<0xDC00).contains(code), at + 1 < scalars.count,
                           scalars[at] == "\\", scalars[at + 1] == "u" {
                            let save = at
                            at += 2
                            if let low = hex4(), (0xDC00..<0xE000).contains(low) {
                                code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                            } else {
                                at = save
                            }
                        }
                        out.append(Unicode.Scalar(code) ?? "\u{FFFD}")
                    default: return nil
                    }
                } else {
                    out.append(c)
                    at += 1
                }
            }
            return nil
        }

        mutating func hex4() -> UInt32? {
            guard at + 4 <= scalars.count,
                  let v = UInt32(String(String.UnicodeScalarView(scalars[at..<at + 4])), radix: 16) else { return nil }
            at += 4
            return v
        }

        mutating func object() -> OrderedJSON? {
            at += 1
            var pairs: [(String, OrderedJSON)] = []
            skipSpace()
            if at < scalars.count, scalars[at] == "}" { at += 1; return .object(pairs) }
            while true {
                skipSpace()
                guard at < scalars.count, scalars[at] == "\"", let key = string() else { return nil }
                skipSpace()
                guard at < scalars.count, scalars[at] == ":" else { return nil }
                at += 1
                guard let v = value() else { return nil }
                pairs.append((key, v))
                skipSpace()
                guard at < scalars.count else { return nil }
                if scalars[at] == "," { at += 1; continue }
                if scalars[at] == "}" { at += 1; return .object(pairs) }
                return nil
            }
        }

        mutating func array() -> OrderedJSON? {
            at += 1
            var items: [OrderedJSON] = []
            skipSpace()
            if at < scalars.count, scalars[at] == "]" { at += 1; return .array(items) }
            while true {
                guard let v = value() else { return nil }
                items.append(v)
                skipSpace()
                guard at < scalars.count else { return nil }
                if scalars[at] == "," { at += 1; continue }
                if scalars[at] == "]" { at += 1; return .array(items) }
                return nil
            }
        }
    }
}
