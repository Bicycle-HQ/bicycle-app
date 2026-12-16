import Foundation

/// A seam so the order of `finish()` and `reset()` at a turn end is testable; CanvasMac cannot be imported by tests.
public protocol EouTurnBoundary: Sendable {
    func finishTurn() async throws -> String

    /// Zeroes the encoder caches and decoder state that `finishTurn()` leaves alone.
    func resetTurn() async

    func partialTranscript() async -> String
}

public extension EouTurnBoundary {
    /// `finishTurn()` alone leaves the overlapped tail undecoded; without `resetTurn()` it surfaces as the next turn's partial.
    func confirmAndResetTurn() async throws -> String {
        let text = try await finishTurn()
        await resetTurn()
        return text
    }
}
