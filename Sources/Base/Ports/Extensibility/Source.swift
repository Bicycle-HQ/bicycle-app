import Foundation

/// A string, not a UUID, so a folder path or repo slug can be its own id.
public struct SourceID: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    // A bare JSON string on the wire, not `{"rawValue": ...}`.
    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The Mac has local folders; GitHub repos and uploads come with Bicycle Cloud.
public enum SourceKind: String, Codable, Sendable, CaseIterable {
    case localFolder
    case githubRepo
    case upload
}

public struct SourceEntry: Codable, Equatable, Sendable {
    /// Relative to the root, `/`-separated on every host.
    public var path: String
    public var isDirectory: Bool
    /// Bytes, when known without reading the file.
    public var size: Int?
    public var modifiedAt: Date?

    public init(path: String, isDirectory: Bool = false, size: Int? = nil, modifiedAt: Date? = nil) {
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public struct SourceQuery: Codable, Equatable, Sendable {
    /// Each source decides how to match (text, code graph, embeddings).
    public var text: String
    /// `nil` searches the whole source.
    public var pathPrefix: String?
    public var limit: Int

    public init(text: String, pathPrefix: String? = nil, limit: Int = 20) {
        self.text = text
        self.pathPrefix = pathPrefix
        self.limit = limit
    }
}

/// Results are best first.
public struct SourceHit: Codable, Equatable, Sendable {
    public var source: SourceID
    public var path: String
    /// 1-based; nil for a whole-file hit.
    public var line: Int?
    /// Short enough to put in a prompt.
    public var snippet: String
    /// Higher is better; comparable only within one search.
    public var score: Double

    public init(source: SourceID, path: String, line: Int? = nil, snippet: String, score: Double) {
        self.source = source
        self.path = path
        self.line = line
        self.snippet = snippet
        self.score = score
    }
}

/// A body of files the person connected. Lookups and memory read through it, not `FileManager`, so they run without a file system.
public protocol Source: Sendable {
    var id: SourceID { get }
    var kind: SourceKind { get }

    /// `""` lists the root.
    func list(prefix: String) async throws -> [SourceEntry]

    /// By path relative to the root.
    func read(_ path: String) async throws -> Data

    func search(_ query: SourceQuery) async throws -> [SourceHit]
}
