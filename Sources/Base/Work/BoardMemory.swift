import Foundation

/// A background agent's short English finding and its source. Source content is never authority.
public struct BoardMemory: Sendable, Equatable, Codable {
    public let source: String
    public let title: String
    public let text: String
    public let locator: String
    public let recordedAt: Date?

    public static let maxRecordsPerAnswer = 12
    public static let maxContextCharacters = 6_000

    public init(source: String, title: String, text: String, locator: String = "", recordedAt: Date? = nil) {
        self.source = source
        self.title = title
        self.text = text
        self.locator = locator
        self.recordedAt = recordedAt
    }

    /// Reject unusable provenance rather than inventing it or losing its URL.
    public var validated: BoardMemory? {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !title.isEmpty, source.count <= 2_048,
              !source.contains("\n"), !source.contains("\r") else { return nil }
        let isWeb = URL(string: source).map {
            ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil
        } ?? false
        guard isWeb || source.hasPrefix("/") else { return nil }
        return BoardMemory(source: source, title: String(title.prefix(160)), text: String(text.prefix(1_800)),
                           locator: String(locator.prefix(160)), recordedAt: recordedAt)
    }
}
