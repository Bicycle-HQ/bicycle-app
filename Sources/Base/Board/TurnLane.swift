import Foundation

/// Which kind of turn started a piece of work. Fixed at creation; lines about that work are routed by it.
public enum TurnLane: String, Sendable, Equatable, Codable {
    /// Speech, or a click in a voice conversation: lines are spoken.
    case spoken
    /// Typed into the transcript: lines are written there.
    case typed
}
