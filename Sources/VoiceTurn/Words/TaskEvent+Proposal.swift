import Foundation
import Base

public extension TaskEvent {

    /// App-owned, like the other `_` keys: no model writes it.
    static let proposalKey = "_task_event"

    /// nil when the model built the input itself.
    static func proposal(in input: [String: String]) -> TaskProposal? {
        input[proposalKey].flatMap { TaskProposal(rawValue: $0.lowercased()) }
    }
}
