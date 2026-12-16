import Foundation

/// For `needs_work` from `JevThresholds.backgroundWorkOffer` up to `backgroundWork`.
public enum UnsureBandChoice: String, Sendable, Equatable, CaseIterable, Codable {
    /// Answer from what Canvas has.
    case answer
    case send

    public static let storageKey = "unsureBand"

    /// Absent, unknown or the removed "ask" value is `answer`.
    public init(stored: String?) {
        self = stored.flatMap(Self.init(rawValue:)) ?? .answer
    }

    public var displayName: String {
        switch self {
        case .answer: return "Answer without one"
        case .send: return "Send an agent"
        }
    }
}
