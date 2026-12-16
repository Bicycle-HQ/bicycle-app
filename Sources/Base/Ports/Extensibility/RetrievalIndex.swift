import Foundation

public struct RetrievalQuery: Codable, Equatable, Sendable {
    public var text: String
    /// `nil` searches everything the index holds.
    public var boardID: UUID?
    public var limit: Int

    public init(text: String, boardID: UUID? = nil, limit: Int = 8) {
        self.text = text
        self.boardID = boardID
        self.limit = limit
    }
}

/// Results are best first.
public struct RetrievalHit: Codable, Equatable, Sendable {
    /// So the reply can say where it came from.
    public enum Origin: Codable, Equatable, Sendable {
        case conversation
        /// A fact the knowledge base kept.
        case fact
        case source(SourceID, path: String)
    }

    /// Stable within the index, for de-duplicating across turns.
    public var id: String
    public var text: String
    /// Higher is better; comparable only within one search.
    public var score: Double
    public var origin: Origin

    public init(id: String, text: String, score: Double, origin: Origin) {
        self.id = id
        self.text = text
        self.score = score
        self.origin = origin
    }
}

/// Finds passages relevant to a turn: from the conversation alone, or also from `Embedding` and `Source`s when the host has them.
public protocol RetrievalIndex: Sendable {
    func search(_ query: RetrievalQuery) async throws -> [RetrievalHit]
}
