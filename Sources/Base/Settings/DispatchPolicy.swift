import Foundation

/// How much asking before a brief leaves the conversation. `confirmWrites` and `agentDecides` behave the same.
public enum DispatchPolicy: String, Codable, CaseIterable, Sendable {
    case confirmEverything
    /// Dispatch immediately; concrete agent permission requests still ask.
    case confirmWrites
    /// Dispatch immediately; concrete agent permission requests still ask.
    case agentDecides

    public var displayName: String {
        switch self {
        case .confirmEverything: return "Confirm everything"
        case .confirmWrites: return "Confirm only writes"
        case .agentDecides: return "Let the agent judge"
        }
    }

    public var consequence: String {
        switch self {
        case .confirmEverything:
            return "Bicycle asks before every brief it sends, questions included. "
                + "Nothing leaves the conversation until you have said yes out loud."
        case .confirmWrites:
            return "Bicycle sends the brief immediately. The running agent still asks "
                + "before tool calls that require your permission."
        case .agentDecides:
            return "Bicycle sends the brief immediately. The running agent still asks "
                + "before tool calls that require your permission."
        }
    }
}
