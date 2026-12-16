import Foundation

/// What the turn engine's wiring needs from the host's background work.
@MainActor
public protocol SessionHosting: AnyObject, Sendable {
    /// A host with no boards answers `[]`.
    var boards: [Board] { get }

    var boardTasks: BoardTaskStore { get }

    /// For each board's open tasks (`AppBoardStateProvider.openTasks`).
    var workTasks: [WorkTask] { get }
    var workRuns: [WorkRun] { get }

    /// The island author's question about `islandID` to the board's agent. `nil` with no agent or no answer.
    func askBoardAgent(_ question: String, onBoard boardID: UUID, islandID: String?) async -> String?

    /// A deep run's queued question resumes its task's agent session. `nil` when not resumed.
    func resumeDeepRun(taskID: UUID, message: String) -> UUID?
}

extension SessionHosting {
    /// The board's scope when a board is pinned to the session, else the session's own.
    public func conversationScope(sessionID: String) -> ConversationScope {
        if let board = boards.first(where: { $0.sessionID == sessionID }) {
            return .board(id: board.id, sessionID: sessionID)
        }
        return .session(id: sessionID)
    }

    /// `nil` when unknown.
    public func boardFolder(_ boardID: UUID) -> String? {
        boards.first(where: { $0.id == boardID })?.cwd
    }

    public var hasRunningWork: Bool {
        workRuns.contains { $0.finishedAt == nil }
    }
}
