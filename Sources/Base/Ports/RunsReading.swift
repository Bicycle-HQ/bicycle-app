import Foundation

/// As read at a turn's start.
public struct RunsSnapshot: Sendable, Equatable {
    public var lookups: [WorkRun]
    public var dispatches: [PendingDispatch]

    public init(lookups: [WorkRun] = [], dispatches: [PendingDispatch] = []) {
        self.lookups = lookups
        self.dispatches = dispatches
    }
}

/// Implemented by the session manager; read by the board context provider at turn start.
public protocol RunsReading: Sendable {
    /// Empty for an unknown board. One main-actor hop.
    func snapshot(board: UUID) async -> RunsSnapshot
}
