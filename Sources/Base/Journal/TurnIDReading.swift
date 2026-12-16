import Foundation

/// Kept out of `ConversationLedger` so the voice loop's seam stays minimal; used by the summariser and the typed-turn gate.
public protocol TurnIDReading: Sendable {
    func newestTurnID(_ scope: ConversationScope) throws -> Int64?
}
