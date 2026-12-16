import Foundation

/// Moving to a different session ends the live conversation, so the voice target is always the
/// session on screen.
public enum VoiceSessionBinding {

    /// A redundant selection of the same id never ends a live conversation.
    public static func shouldEndConversation(boundTo: String?, nowSelected: String?) -> Bool {
        guard let boundTo else { return false }
        return boundTo != nowSelected
    }

    /// Holds back voice lines about a board the person has left; the island and Activity row still land.
    public static func speaksAbout(board: UUID?, onScreen: UUID?) -> Bool {
        guard let board else { return true }
        return board == onScreen
    }
}
