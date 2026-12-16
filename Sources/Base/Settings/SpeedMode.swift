import Foundation

// The rest of fast mode is in CanvasCore (FastMode.swift).

/// The two lanes resolve independently.
public enum ModelLane: String, Sendable, Equatable, Codable, CaseIterable {
    /// Answers out loud.
    case voice
    /// Writes explanation cards.
    case card

    public var displayName: String {
        switch self {
        case .voice: return "Voice agent"
        case .card: return "Explanation cards"
        }
    }
}

/// Bicycle's hosted fast gateway, or the account the person already pays for.
public enum SpeedMode: String, Sendable, Equatable, Codable, CaseIterable {
    /// Canvas's included model, with a daily token allowance.
    case fast
    /// The connected Claude or ChatGPT account; nothing charged by Canvas.
    case ownSubscription

    public var displayName: String {
        switch self {
        case .fast: return "Bicycle Cloud"
        case .ownSubscription: return "Your own subscription"
        }
    }

    public func consequence(for lane: ModelLane) -> String {
        switch self {
        case .fast:
            return "Uses Bicycle Cloud's hosted fast gateway. Bicycle Cloud chooses the model and fallback."
        case .ownSubscription:
            return "Spends the account you have already connected. Bicycle charges nothing "
                + "for it and sets no daily limit."
        }
    }
}
