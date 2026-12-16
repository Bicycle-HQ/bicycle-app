import Foundation

/// Persists the dispatches `DispatchTracker` waits on, so quitting between "brief sent" and "Stop event" keeps the correlation.
public protocol DispatchLedger: Sendable {
    /// Called before the socket write or spawn, so a crash in between leaves a record.
    func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws
    func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID, promptID: String, window: TurnWindow) throws
    /// Withdrawn (the send failed) or expired (outlived correlation).
    func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws
    /// Open dispatches grouped by session, oldest first; keyed by session because older rows have no board id.
    func openDispatches() throws -> [String: [PendingDispatch]]
}
