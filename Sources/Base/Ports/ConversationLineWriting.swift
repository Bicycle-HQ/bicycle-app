import Foundation

/// Writes Canvas's own lines and task results into a conversation. Implemented by `ConversationHistoryStore`.
public protocol ConversationLineWriting: ConversationHistoryReading {
    @discardableResult func appendCanvasLine(_ text: String) async -> [ConversationMessage]
    @discardableResult func appendAgent(_ text: String) async -> [ConversationMessage]
}
