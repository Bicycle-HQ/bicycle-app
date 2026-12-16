import Foundation

/// One finished background job, the single shape every job reaches `FactStoreWriting.recordJobFinished` in.
public struct BackgroundJobResult: Sendable, Equatable {

    /// Derived from `content`, never stored, so the two cannot disagree.
    public enum Kind: String, Sendable, Equatable {
        case dispatch
        case typed
        case lookup
    }

    public enum Content: Sendable, Equatable {
        /// A brief whose card resolved `.ready`. The window is optional: a Codex run has no transcript.
        case dispatch(Digest, TurnWindow?)
        /// Typed into the session; only the Stop hook's `last_assistant_message`, no digest.
        case typed(message: String)
        case lookup(LookupAnswer)
    }

    /// `nil` for old cards and typed turns with no board; the manager pass skips such jobs.
    public let boardID: UUID?

    /// Dispatch or typed: the `TurnIdentity` id, so a replayed card gets the same id. Lookup: the run id, lowercased.
    public let jobID: String

    /// Empty for a typed turn.
    public let brief: String

    /// For a lookup, the board's own session, not the lookup child's.
    public let sessionID: String

    /// Empty and `nil` mean the same to every writer.
    public let repoPath: String?

    /// A card's `resolvedAt`, a Stop event's `receivedAt`, or a lookup's `finishedAt`.
    public let finishedAt: Date

    public let content: Content

    public var kind: Kind {
        switch content {
        case .dispatch: .dispatch
        case .typed: .typed
        case .lookup: .lookup
        }
    }

    public init(boardID: UUID?, jobID: String, brief: String, sessionID: String,
                repoPath: String?, finishedAt: Date, content: Content) {
        self.boardID = boardID
        self.jobID = jobID
        self.brief = brief
        self.sessionID = sessionID
        self.repoPath = repoPath
        self.finishedAt = finishedAt
        self.content = content
    }
}

/// Only `.saved` or `.skipped` stamp `factsRecordedAt`; others are retried at next launch.
public enum JobRecordOutcome: Sendable, Equatable {
    case saved
    case truncated
    case refused
    case failed(String)
    /// Deliberately not written; do not retry.
    case skipped(String)

    public var marksRecorded: Bool {
        switch self {
        case .saved, .skipped: true
        case .truncated, .refused, .failed: false
        }
    }
}
