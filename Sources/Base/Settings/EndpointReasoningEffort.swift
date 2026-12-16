import Foundation

/// A bring-your-own endpoint's effort, on Inception's scale, so `xhigh` never reaches an endpoint. Sent as `reasoning_effort`.
public enum EndpointReasoningEffort: String, Sendable, Equatable, Codable, CaseIterable {
    /// Send no field: an endpoint unaware of `reasoning_effort` may reject it.
    case endpointDefault
    case instant
    case low
    case medium
    case high

    public var displayName: String {
        switch self {
        case .endpointDefault: return "Endpoint default (send no field)"
        case .instant: return "Instant"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }

    /// Nil when nothing should be sent.
    public var wireValue: String? {
        self == .endpointDefault ? nil : rawValue
    }
}
