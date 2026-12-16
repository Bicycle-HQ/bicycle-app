import Foundation

/// An event plan's `.voice` piece, answered by `LLMProcessor` with no person's turn.
/// `stillCurrent` is asked before any text is spoken: `false` drops the reply unheard. `operationID` `nil` mints one.
public struct EventVoiceFrame: Frame {
    public let plan: Decide.TurnPlan
    public let history: [ConversationMessage]
    public let stillCurrent: (@Sendable () async -> Bool)?
    public let operationID: UUID?

    public init(plan: Decide.TurnPlan, history: [ConversationMessage] = [],
                stillCurrent: (@Sendable () async -> Bool)? = nil, operationID: UUID? = nil) {
        self.plan = plan
        self.history = history
        self.stillCurrent = stillCurrent
        self.operationID = operationID
    }
}
