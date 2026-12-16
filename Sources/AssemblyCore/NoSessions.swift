import Foundation
import Base

/// A host with no background work (web v1).
@MainActor
public final class NoSessions: SessionHosting {
    public let boardTasks = BoardTaskStore()

    public init() {}

    public var boards: [Board] { [] }
    public var workTasks: [WorkTask] { [] }
    public var workRuns: [WorkRun] { [] }

    public func askBoardAgent(_ question: String, onBoard boardID: UUID, islandID: String?) async -> String? {
        Trace.line("authoring needs — board \(boardID.uuidString.prefix(8)) has no session to ask (no sessions)")
        return nil
    }

    public func resumeDeepRun(taskID: UUID, message: String) -> UUID? { nil }
}
