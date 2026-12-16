import Foundation
import Base

/// Duplicate Board re-mints every Canvas-minted id and rewrites what names it. UUIDs are rewritten
/// anywhere; name ids only as whole id-field values.
public struct BoardIDRemap: Sendable, Equatable {
    /// Keyed by lowercased UUID.
    public private(set) var uuids: [String: UUID] = [:]
    public private(set) var names: [String: String] = [:]

    public init(boardID: UUID, to newBoardID: UUID) {
        uuids[boardID.uuidString.lowercased()] = newBoardID
    }

    public init(_ map: BoardIDMap) {
        uuids = map.uuids
        names = map.names
    }

    public var map: BoardIDMap { BoardIDMap(uuids: uuids, names: names) }

    public mutating func mint(uuidsIn string: String) {
        for token in Self.tokens(in: string) where uuids[token.lowercased()] == nil {
            uuids[token.lowercased()] = UUID()
        }
    }

    /// An id without a UUID is re-minted as `<id>-<uuid>`.
    public mutating func mint(objectID id: String) {
        guard !id.isEmpty else { return }
        if Self.tokens(in: id).isEmpty {
            if names[id] == nil { names[id] = "\(id)-\(UUID().uuidString.lowercased())" }
        } else {
            mint(uuidsIn: id)
        }
    }

    /// Keeps the case each UUID was written in.
    public func rewrite(_ string: String) -> String {
        let found = Self.tokenRanges(in: string)
        guard !found.isEmpty else { return string }
        var out = string
        for range in found.reversed() {
            let token = String(string[range])
            guard let new = uuids[token.lowercased()] else { continue }
            let lower = new.uuidString.lowercased()
            out.replaceSubrange(range, with: token == token.lowercased() ? lower : lower.uppercased())
        }
        return out
    }

    /// A block anchor `<island>#<block>` is replaced by the part before `#`.
    public func rewrite(id: String) -> String {
        if let named = names[id] { return named }
        if let hash = id.firstIndex(of: "#"), let named = names[String(id[..<hash])] {
            return named + id[hash...]
        }
        return rewrite(id)
    }

    public func rewrite<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: rewrite(json: JSONEncoder().encode(value)))
    }

    /// An `objectJSON` or `json` string is itself JSON and is rewritten the same way; non-JSON data
    /// comes back unchanged.
    public func rewrite(json data: Data) -> Data {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let out = try? JSONSerialization.data(withJSONObject: walk(value, key: nil),
                                                    options: [.fragmentsAllowed, .withoutEscapingSlashes])
        else { return data }
        return out
    }

    private func walk(_ value: Any, key: String?) -> Any {
        switch value {
        case let dictionary as [String: Any]:
            var out: [String: Any] = [:]
            for (k, v) in dictionary { out[rewrite(k)] = walk(v, key: k) }
            return out
        case let array as [Any]:
            return array.map { walk($0, key: key) }
        case let string as String:
            if key == "objectJSON" || key == "json" {
                return String(decoding: rewrite(json: Data(string.utf8)), as: UTF8.self)
            }
            return key.map(Self.isIDKey) == true ? rewrite(id: string) : rewrite(string)
        default:
            return value
        }
    }

    static func isIDKey(_ key: String) -> Bool {
        key == "id" || key.hasSuffix("ID") || key == "from" || key == "to" || key == "parent"
    }

    // MARK: - UUID tokens

    private static let pattern = try! NSRegularExpression(
        pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")

    static func tokens(in string: String) -> [String] {
        tokenRanges(in: string).map { String(string[$0]) }
    }

    private static func tokenRanges(in string: String) -> [Range<String.Index>] {
        pattern.matches(in: string, range: NSRange(string.startIndex..., in: string))
            .compactMap { Range($0.range, in: string) }
    }
}
