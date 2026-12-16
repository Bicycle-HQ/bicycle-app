import Foundation

/// Trace and test only; it changes nothing about what the answer does.
public enum ConsentRoute: String, Sendable, Equatable {
    case voice
    case island
    case bell
    case osNotification
    case board
    case typed
}

public enum ConsentReply: Sendable, Equatable {
    case yes
    /// Yes, and stop asking about edits this run. Only where the question offered it; elsewhere a plain yes.
    case yesToAll
    case no
    case conditional(String)
    case unrelated(String)
    /// Unreadable or not heard. Not a no.
    case unanswered(reason: String)
}

public enum ConsentReplyAction: Sendable, Equatable {
    /// Settled on the voice lane; stop listening for it.
    case close
    /// Pass the reply on as a turn; the consent stays open and a later reply may still answer it until the minute is up.
    case handOnTurn
    /// Hold the reply until the question closes.
    case keepOpen
}

public enum ConsentVerdict: Sendable, Equatable {
    case allow
    case allowAll
    case deny
    /// Nobody answered within the minute.
    case timedOut
    /// A conditional yes nothing can confirm while the tool call waits.
    case conditionUnconfirmed
}
