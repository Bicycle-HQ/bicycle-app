import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Replaces only the leaves `JSONSerialization` rejects (non-finite numbers, `Date`, `Data`), so one bad leaf does not drop a whole island message. Foundation-only.
public enum JSONBodySanitizer {
    /// `path` uses `key` / `[index]` segments rooted at `$` (e.g. `elements[0].x`).
    public struct Report: Equatable, Sendable {
        public let path: String
        public let reason: String

        public init(path: String, reason: String) {
            self.path = path
            self.reason = reason
        }
    }

    /// Dictionary keys are visited in sorted order so `reports` is reproducible.
    public static func sanitize(_ object: Any) -> (object: Any, reports: [Report]) {
        var reports: [Report] = []
        let result = walk(object, path: "$", isRoot: true, reports: &reports)
        return (result, reports)
    }

    private static func walk(_ value: Any, path: String, isRoot: Bool, reports: inout [Report]) -> Any {
        // Order matters: NSNull, Bool (CFBoolean subtype), NSNumber, collections, convertible leaves, catch-all.
        if value is NSNull {
            return value
        }

        if let number = value as? NSNumber {
            if JSONObjectValues.isBoolean(number) {
                return number
            }
            let double = number.doubleValue
            if double.isFinite {
                return number
            }
            reports.append(Report(path: path, reason: "non-finite number"))
            return NSNull()
        }

        if let string = value as? String {
            return string
        }

        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for key in dict.keys.sorted() {
                let childPath = isRoot ? key : "\(path).\(key)"
                out[key] = walk(dict[key] as Any, path: childPath, isRoot: false, reports: &reports)
            }
            return out
        }

        if let array = value as? [Any] {
            var out: [Any] = []
            out.reserveCapacity(array.count)
            for (index, sub) in array.enumerated() {
                let childPath = isRoot ? "[\(index)]" : "\(path)[\(index)]"
                out.append(walk(sub, path: childPath, isRoot: false, reports: &reports))
            }
            return out
        }

        if let date = value as? Date {
            reports.append(Report(path: path, reason: "date"))
            return ISO8601DateFormatter().string(from: date)
        }

        if let data = value as? Data {
            reports.append(Report(path: path, reason: "data"))
            return data.base64EncodedString()
        }

        // A dictionary with a non-String key never matches the `[String: Any]` cast above.
        if value is NSDictionary {
            reports.append(Report(path: path, reason: "non-string key"))
            return NSNull()
        }

        let typeName = String(describing: type(of: value))
        reports.append(Report(path: path, reason: "unsupported \(typeName)"))
        return String(describing: value)
    }
}
