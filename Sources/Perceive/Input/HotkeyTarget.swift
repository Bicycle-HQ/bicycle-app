import Foundation
import Base

/// The key acts on the selected board, decided only here. A refusal carries a sentence, since the
/// person is in another app.
public enum HotkeyTarget<Session: Sendable & Equatable>: Sendable, Equatable {
    case board(Board, Session)
    case none(reason: String)

    /// Both arguments must come from `SessionManager`; resolving from anything else adds a second targeting rule.
    public static func resolve(selectedBoard: Board?, session: Session?) -> HotkeyTarget {
        guard let board = selectedBoard else {
            // Without a board there is no target, however live the session.
            return .none(reason: "Select a board first — the key acts on the board you have selected.")
        }
        guard let session else {
            // The board's name is in the sentence because the person is looking at another app.
            return .none(reason: "\(board.name) has no running session — reattach it in Bicycle.")
        }
        return .board(board, session)
    }

    public var board: Board? {
        guard case let .board(board, _) = self else { return nil }
        return board
    }
}
