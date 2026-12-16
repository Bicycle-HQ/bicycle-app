import Foundation

/// Implemented by `ConversationHistoryStore`.
public protocol ConversationHistoryReading: Sendable {
    var messages: [ConversationMessage] { get async }
}
