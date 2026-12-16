import Base
import Runtime
import KnowledgeBase
import Foundation

extension ProcessRunner.ToolFlight {
    /// Same tool-call detection as WorkingIslandDriver, so the idle rule and the "tool waiting" note never disagree.
    func accept(_ event: AgentStreamEvent) {
        switch event.kind {
        case let .toolUse(id, name, _): began(id: id, tool: name)
        case let .toolResult(toolUseID, _, _): ended(id: toolUseID)
        default: break
        }
    }
}
