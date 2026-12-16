import Base
import Foundation

/// Storage belongs to the app, never the agent. A source's findings replace its previous findings on this board atomically.
public protocol BoardMemoryStore: Sendable {
    func storeBoardMemories(_ memories: [BoardMemory], boardID: UUID, runID: UUID) throws
    func searchBoardMemories(boardID: UUID, query: String, limit: Int) throws -> [BoardMemory]
}
