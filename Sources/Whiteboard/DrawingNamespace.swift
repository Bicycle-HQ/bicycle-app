import Foundation

/// The id prefix one drawing's elements share: `"d"` + the operation UUID's first four hex
/// characters + `"_"`.
public enum DrawingNamespace {
    public static func prefix(for operationID: UUID) -> String {
        "d" + String(operationID.uuidString.lowercased().prefix(4)) + "_"
    }

    /// `nil` for an id a model chose (`code`, `node`) or a note's `note:` id.
    public static func of(_ id: String) -> String? {
        guard let cut = id.firstIndex(of: "_") else { return nil }
        let head = id[..<cut]
        guard head.count == 5, head.first == "d",
              head.dropFirst().allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return String(head)
    }
}
