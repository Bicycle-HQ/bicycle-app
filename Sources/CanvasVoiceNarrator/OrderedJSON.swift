import Foundation

/// Printed like Python's `json.dumps(obj, indent=2)`: agents read this shape.
indirect enum OrderedJSON: Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([OrderedJSON])
    case object([(String, OrderedJSON)])

    static func optional(_ value: String?) -> OrderedJSON {
        value.map(OrderedJSON.string) ?? .null
    }

    static func from(_ any: Any?) -> OrderedJSON {
        switch any {
        case nil, is NSNull: return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number) { return .double(number.doubleValue) }
            return .int(number.intValue)
        case let text as String: return .string(text)
        case let list as [Any]: return .array(list.map { from($0) })
        case let map as [String: Any]: return .object(map.keys.sorted().map { ($0, from(map[$0])) })
        default: return .string(String(describing: any!))
        }
    }

    func printed(indent: Int = 0) -> String {
        let pad = String(repeating: " ", count: indent + 2)
        let close = String(repeating: " ", count: indent)
        switch self {
        case .string(let text): return Self.quoted(text)
        case .int(let value): return String(value)
        case .double(let value): return Self.pythonFloat(value)
        case .bool(let value): return value ? "true" : "false"
        case .null: return "null"
        case .array(let items):
            guard !items.isEmpty else { return "[]" }
            return "[\n" + items.map { pad + $0.printed(indent: indent + 2) }.joined(separator: ",\n")
                + "\n" + close + "]"
        case .object(let pairs):
            guard !pairs.isEmpty else { return "{}" }
            return "{\n" + pairs.map { pad + Self.quoted($0.0) + ": " + $0.1.printed(indent: indent + 2) }
                .joined(separator: ",\n") + "\n" + close + "}"
        }
    }

    /// Shortest round-trip digits, always with a decimal point or an exponent.
    private static func pythonFloat(_ value: Double) -> String {
        guard value.isFinite else { return value.isNaN ? "NaN" : (value > 0 ? "Infinity" : "-Infinity") }
        let text = "\(value)"
        return text.contains(".") || text.contains("e") ? text : text + ".0"
    }

    /// Python's default `ensure_ascii` escaping.
    private static func quoted(_ text: String) -> String {
        var out = "\""
        for unit in text.utf16 {
            switch unit {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x20...0x7E: out.unicodeScalars.append(Unicode.Scalar(unit)!)
            default: out += String(format: "\\u%04x", unit)
            }
        }
        return out + "\""
    }
}

/// As Python's `round(x, places)` does for printing.
func rounded(_ value: Double, _ places: Int) -> Double {
    Double(String(format: "%.\(places)f", value)) ?? value
}
