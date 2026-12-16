import Foundation

// Helpers for hand-written wire `Codable`, whose shapes the TypeScript side mirrors.

struct WireKey: CodingKey, ExpressibleByStringLiteral, Hashable {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ stringValue: String) { self.stringValue = stringValue }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
    init(stringLiteral value: String) { self.stringValue = value }
}

extension KeyedDecodingContainer where K == WireKey {
    func req<T: Decodable>(_ key: WireKey, as type: T.Type = T.self) throws -> T {
        try decode(T.self, forKey: key)
    }

    func opt<T: Decodable>(_ key: WireKey, as type: T.Type = T.self) throws -> T? {
        try decodeIfPresent(T.self, forKey: key)
    }

    func or<T: Decodable>(_ key: WireKey, _ fallback: T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback
    }
}

extension KeyedEncodingContainer where K == WireKey {
    mutating func put<T: Encodable>(_ value: T, _ key: WireKey) throws {
        try encode(value, forKey: key)
    }

    mutating func putIf<T: Encodable>(_ value: T?, _ key: WireKey) throws {
        try encodeIfPresent(value, forKey: key)
    }
}
