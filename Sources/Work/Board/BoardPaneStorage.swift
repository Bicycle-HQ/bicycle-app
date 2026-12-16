import Base
import Runtime
import KnowledgeBase
import Foundation

/// Per-board pane keys, named once in a testable target because views and board deletion share them.
public enum BoardPaneStorage {

    /// Retired with the Board | Chat switch; kept so deleting a board removes old values.
    public static func transcriptShownKey(boardID: UUID) -> String {
        "transcript-shown-\(boardID.uuidString)"
    }

    /// Whether the board's terminal panel is open; it reopens on the next launch.
    public static func terminalShownKey(boardID: UUID) -> String {
        "terminal-shown-\(boardID.uuidString)"
    }

    /// Retired; kept so deleting a board removes values from older builds.
    public static func canvasExpandedKey(boardID: UUID) -> String {
        "canvas-expanded-\(boardID.uuidString)"
    }

    /// Retired; kept so deleting a board removes values older builds wrote.
    public static func navigatorCollapsedKey(boardID: UUID) -> String {
        "navigator-collapsed-\(boardID.uuidString)"
    }

    /// Retired; kept so deleting a board removes values from older builds.
    public static func transcriptExpandedKey(_ scope: ConversationScope) -> String {
        switch scope {
        case let .board(id, _): "transcript-expanded-\(id.uuidString)"
        case let .session(id): "transcript-expanded-\(id)"
        }
    }

    /// Forgets every flag a board remembered and returns the count. The session-scoped
    /// `transcript-expanded-<sessionID>` key stays: the session outlives the board.
    @discardableResult
    public static func purge(boardID: UUID, from defaults: UserDefaults) -> Int {
        let keys = [
            transcriptShownKey(boardID: boardID),
            terminalShownKey(boardID: boardID),
            canvasExpandedKey(boardID: boardID),
            navigatorCollapsedKey(boardID: boardID),
            transcriptExpandedKey(.board(id: boardID, sessionID: "")),
        ]
        var removed = 0
        for key in keys where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
            removed += 1
        }
        return removed
    }
}
