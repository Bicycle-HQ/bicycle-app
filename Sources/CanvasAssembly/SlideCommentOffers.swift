import Foundation
import Runtime
import Work

/// Open-slide comments become an offer, never a dispatch: only pressing Apply sends them.
@MainActor
public final class SlideCommentOffers {
    private let post: @MainActor (_ deck: URL, _ label: String, _ detail: String,
                                  _ onApply: @escaping @MainActor () -> Void) -> Void
    private let dispatch: @MainActor (_ boardID: UUID, _ deck: URL, _ words: [String]) -> Void
    private var offered: [String: Int] = [:]

    public init(post: @escaping @MainActor (_ deck: URL, _ label: String, _ detail: String,
                                            _ onApply: @escaping @MainActor () -> Void) -> Void,
                dispatch: @escaping @MainActor (_ boardID: UUID, _ deck: URL, _ words: [String]) -> Void) {
        self.post = post
        self.dispatch = dispatch
    }

    /// Called with the full current list after each change.
    public func commentsChanged(_ comments: [SlideComment], deck: URL, boardID: UUID) {
        let key = deck.standardizedFileURL.path
        let count = comments.count
        // A drop lowers the mark so a later rise is offered again.
        guard count > (offered[key] ?? 0) else {
            offered[key] = count
            return
        }
        offered[key] = count
        let label = count == 1 ? "Slides — 1 comment" : "Slides — \(count) comments"
        let detail = count == 1 ? "1 comment, apply it?" : "\(count) comments, apply them?"
        // Each comment, where the person left it, is their words for the agent brief.
        let words = comments.map { "\($0.file):\($0.line) — \($0.text)" }
        let dispatch = self.dispatch
        post(deck, label, detail) { dispatch(boardID, deck, words) }
    }
}

public extension SessionNotification.Action {
    static let apply = SessionNotification.Action(title: "Apply", value: "apply")
}
