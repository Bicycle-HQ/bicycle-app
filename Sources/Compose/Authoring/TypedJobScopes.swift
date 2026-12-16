import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Authoring jobs a typed run started, with the board scope to write their lines to. Every landing goes through `land`, silent or not, so no entry outlives its job.
public struct TypedJobScopes: Sendable, Equatable {
    private var scopes: [UUID: ConversationScope] = [:]

    public init() {}

    public var count: Int { scopes.count }

    public mutating func note(_ jobID: UUID, startedBy run: WorkRun) {
        if run.lane == .typed { scopes[jobID] = run.scope }
    }

    /// Removed. `nil` for a job a spoken run started.
    public mutating func take(_ jobID: UUID) -> ConversationScope? {
        scopes.removeValue(forKey: jobID)
    }

    /// The entry is removed whatever happens; `nil` when the landing is silent.
    public mutating func land(_ jobID: UUID, line: String?) -> (line: String, typedScope: ConversationScope?)? {
        let scope = take(jobID)
        guard let line else { return nil }
        return (line, scope)
    }
}
