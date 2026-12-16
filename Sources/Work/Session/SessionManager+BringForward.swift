import Base
import KnowledgeBase
import Foundation

extension SessionManager {
    /// A question's banner also brings its board forward; `nil` for every other banner.
    package func sessionToRaise(forDismissedNotification id: SessionNotification.ID) -> String? {
        guard let requestID = notifications.items.first(where: { $0.id == id })?.permissionRequestID,
              let pending = permissions.pending.first(where: { $0.id == requestID })
        else { return nil }
        return pending.source.sessionID
    }

    package func bringForward(sessionID: String) {
        guard let board = boards.first(where: { $0.sessionID == sessionID }) else { return }
        selectedSessionID = board.id.uuidString
    }

    /// A paste on a board nobody is talking to is kept, not spoken.
    package func isTalking(boardID: UUID, conversationIsLive: Bool, conversationSessionID: String?) -> Bool {
        guard conversationIsLive,
              let board = boards.first(where: { $0.id == boardID })
        else { return false }
        return conversationSessionID == board.sessionID
    }
}

extension SessionManager {
    package func keywordHarness(forSessionID sessionID: String) -> HarnessID {
        lookupVerb(forSessionID: sessionID) ?? registry.defaultID
    }

    /// Warming a board discards the previous board's keyword index; `leavesWhenNone` discards it when nothing is selected.
    package func warmSelectedBoard(retrieval: BoardRetrievalService?, leavesWhenNone: Bool,
                                   refreshKeywords: (HarnessID, String) -> Void) {
        if let board = selectedBoard {
            retrieval?.warm(boardID: board.id, repoPath: board.indexRepoPath)
            boardOpened(board)
            refreshKeywords(keywordHarness(forSessionID: board.sessionID), board.cwd)
        } else if leavesWhenNone {
            retrieval?.leaveOpenBoard()
        }
    }
}

extension Board {
    package var indexRepoPath: String? { cwd.isEmpty ? nil : cwd }
}
