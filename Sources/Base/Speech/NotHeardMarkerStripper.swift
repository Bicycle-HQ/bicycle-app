import Foundation

/// Where the person stopped hearing a cut reply. Only the chat ledger keeps the mark; the model's history keeps
/// the heard part alone (`ConversationMessage.recorded`).
public enum NotHeardMarkerStripper {
    public static let marker = "[not heard from here]"

    public static func heardPart(of text: String) -> String {
        guard let range = text.range(of: marker) else { return text }
        return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension ConversationMessage {
    /// A recorded line as the model keeps it: of Bicycle's words, only the part the person heard. `nil` when
    /// they heard none of it, so it is not part of the conversation.
    public static func recorded(role: Role, text: String, prefix: String = "") -> ConversationMessage? {
        guard role != .user, text.contains(NotHeardMarkerStripper.marker) else {
            return ConversationMessage(role: role, text: prefix + text)
        }
        let heard = NotHeardMarkerStripper.heardPart(of: text)
        let words = heard.split(whereSeparator: \.isWhitespace).count
        guard words > 0 else { return nil }
        return ConversationMessage(role: role, text: prefix + heard, heardWords: words)
    }
}
