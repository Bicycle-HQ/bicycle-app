import Foundation

/// A brief sent into a session and not yet confirmed finished.
public struct PendingDispatch: Sendable, Equatable {
    public let brief: String
    /// Correlation matches this, never the brief text, which another peer can send or quote.
    public let token: String
    public let dispatchedAt: Date
    /// Transcript size at dispatch; the brief's own turn is recorded after it.
    public let transcriptOffset: UInt64
    /// The dispatch must close in the scope it opened. `nil` for a session with no board.
    public let boardID: UUID?

    public init(brief: String, token: String, dispatchedAt: Date, transcriptOffset: UInt64,
                boardID: UUID? = nil) {
        self.brief = brief
        self.token = token
        self.dispatchedAt = dispatchedAt
        self.transcriptOffset = transcriptOffset
        self.boardID = boardID
    }

    /// Derived, not stored, so a rehydrated dispatch carries it too.
    public var taskStatement: String { WorkRun.taskStatement(in: brief) ?? brief }

    public func scope(sessionID: String) -> ConversationScope {
        if let boardID { .board(id: boardID, sessionID: sessionID) } else { .session(id: sessionID) }
    }
}
