import Base
import Foundation

/// Whether a board's working memory context has loaded. Says only that it loads, never what memory holds.
public enum BoardContextState: Sendable, Equatable {
    /// The detailed L1 is being written, or under half the document chunks are embedded for a board that holds Talk.
    case loading
    case ready

    public static let loadingTitle = "Loading context…"

    public static func readiness(_ base: ConversationPresentation.Readiness,
                                 context: BoardContextState) -> ConversationPresentation.Readiness {
        guard context == .loading else { return base }
        if case .unavailable = base { return base }
        return .preparing(loadingTitle)
    }

    /// Loading until half the document chunks are embedded; the rest embed without holding Talk.
    public static func combined(memory: BoardContextState, index: BoardEmbeddingProgress?) -> BoardContextState {
        guard let index else { return memory }
        // Talk waits for the open board's keyword index on every board.
        if index.keywordIndexPending { return .loading }
        // A board indexed in the background when it opened does not hold Talk.
        guard index.holdsTalk else { return memory }
        return index.talkReady ? .ready : .loading
    }

    /// Never to start one while loading, always to stop a live one.
    public func hotkeyMayToggle(conversationLive: Bool) -> Bool {
        conversationLive || self != .loading
    }
}
