import Base
import Foundation

extension SessionManager: SessionHosting {
    public var workTasks: [WorkTask] { lookups.tasks }
    public var workRuns: [WorkRun] { lookups.runs }

    public func askBoardAgent(_ question: String, onBoard boardID: UUID, islandID: String?) async -> String? {
        guard let board = boards.first(where: { $0.id == boardID }), let session = session(for: board) else {
            Trace.line("authoring needs — board \(boardID.uuidString.prefix(8)) has no session to ask")
            return nil
        }
        return await askBoardAgent(question, from: session, islandID: islandID)
    }

    public func resumeDeepRun(taskID: UUID, message: String) -> UUID? {
        let outcome = lookups.followUp(.askAgent(message, by: WorkTask.person), to: taskID)
        if case let .resumed(runID) = outcome { return runID }
        return nil
    }
}
