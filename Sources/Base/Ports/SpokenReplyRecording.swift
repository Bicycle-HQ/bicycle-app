import Foundation

/// Implemented by Compose's `ConversationHistoryStore`.
public protocol SpokenReplyRecording: ConversationLineWriting {
    var hasPendingSpokenReply: Bool { get async }
    func finishSpokenReply(playedSeconds: Double, interrupted: Bool) async
    func requestUserTurnMerge() async
    /// Words spoken after an outcome are never merged into it.
    func noteTurnOutcome() async
    /// The pending turn's reply began playing: later words start a turn of their own.
    func noteReplyStarted() async
    /// Closes the message so the next words start their own.
    func closeAbandonedTurn() async
    func recordInterruptedCanvasLine(_ heard: String) async
    @discardableResult func appendAssistant(_ text: String) async -> [ConversationMessage]
}

/// Kept apart so `SpokenReplyRecording` holds only writes.
public protocol FixedCanvasLineClassifying: Sendable {
    /// `CanvasLines.isFixedLine`.
    func isFixedCanvasLine(_ text: String) -> Bool
}
