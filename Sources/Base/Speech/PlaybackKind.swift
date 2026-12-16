import Foundation

/// Decides the latency budget: a reply is awaited, an announcement is unasked and must land at its gap.
public enum PlaybackKind: String, Sendable, Equatable {
    case reply
    case announcement
}
