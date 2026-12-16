import Foundation

/// Same answers on every platform: Objective-C on Apple, `NSNumber.objCType` and a structural comparison on WASI.
public enum JSONObjectValues {
    /// JSON booleans arrive as `NSNumber`s, so `as? NSNumber` alone cannot tell.
    public static func isBoolean(_ value: Any) -> Bool {
        #if canImport(ObjectiveC)
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        if let number = value as? NSNumber {
            let type = String(cString: number.objCType)
            return type == "c" || type == "B"
        }
        return value is Bool
        #endif
    }

    /// As `NSObject.isEqual` decides.
    public static func isEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        #if canImport(ObjectiveC)
        return (lhs as AnyObject).isEqual(rhs)
        #else
        switch (lhs, rhs) {
        case let (left as String, right as String):
            return left == right
        case (is NSNull, is NSNull):
            return true
        case let (left as NSNumber, right as NSNumber):
            return left == right
        case let (left as [Any], right as [Any]):
            return left.count == right.count && zip(left, right).allSatisfy { isEqual($0, $1) }
        case let (left as [String: Any], right as [String: Any]):
            return left.count == right.count && left.allSatisfy { key, value in
                right[key].map { isEqual(value, $0) } ?? false
            }
        default:
            return false
        }
        #endif
    }
}
