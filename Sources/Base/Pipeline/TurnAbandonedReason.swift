import Foundation

/// Why a turn was abandoned. Carries WHO caused it: the person's own reasons need no word from Canvas; Canvas's do.
public enum TurnAbandonedReason: Sendable, Equatable {
    /// The person talked over the reply. Silent.
    case bargeIn
    /// The person said no to the question holding the work.
    case cancelled
    /// Not addressed to Canvas (room talk, a video). Shown, never spoken.
    case judgedNotARequest
    /// Canvas dropped it for its own reason. The string is written to be said out loud.
    case `internal`(String)
}
