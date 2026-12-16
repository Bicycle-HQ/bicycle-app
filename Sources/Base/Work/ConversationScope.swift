import Foundation

/// A board when there is one (it inherits its session's history); otherwise the session itself.
public enum ConversationScope: Sendable, Equatable, Hashable {
    case board(id: UUID, sessionID: String)
    case session(id: String)

    public var sessionID: String {
        switch self {
        case let .board(_, sessionID): sessionID
        case let .session(id): id
        }
    }

    public var boardID: UUID? {
        if case let .board(id, _) = self { id } else { nil }
    }
}
