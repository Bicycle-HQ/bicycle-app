import Base
import Runtime
import KnowledgeBase
import Foundation

extension SessionManager: RunsReading {
    public func snapshot(board boardID: UUID) async -> RunsSnapshot {
        guard let board = boards.first(where: { $0.id == boardID }) else { return RunsSnapshot() }
        return RunsSnapshot(lookups: lookups.runs(inScopeOf: board.sessionID),
                            dispatches: pendingDispatches(for: board.sessionID))
    }
}
