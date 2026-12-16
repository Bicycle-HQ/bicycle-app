import Foundation

// A board's activity survives relaunch as the rendered facts the card showed, not the raw stream.

/// One rendered fact from a working island's timeline. Cases are additive; an unknown case decodes as nothing.
public enum ActivityFact: Codable, Sendable, Equatable {
    /// Matches `WorkingDocumentBuilder.maxSteps` and the journal's activity cap.
    public static let maxSteps = 40

    /// `parentRule` names the rule that chose the parent island; `result` is where the answer goes, read after a quit.
    case runStarted(brief: String, verb: String, cwd: String, parentIslandID: String?, parentRule: String,
                    result: ResultDestination? = nil)

    /// `title` is stored, not recomputed, so a restored row reads as it did. `path` is the file read.
    case toolUse(id: String, title: String, tool: String, preview: String, path: String?)

    /// The one-line summary or error text, never the payload.
    case toolResult(toolUseID: String, summary: String, isError: Bool)

    /// Already tail-clipped to `WorkingDocumentBuilder.maxFoundSoFarLength`.
    case assistantText(String)

    case waiting(toolUseID: String, tool: String, seconds: Int)

    case permission(tool: String)

    /// `rule` is `answered`, `idle`, `cancelled` or `failed`. `text` is the spoken answer or the failure's sentence.
    case runEnded(rule: String, text: String)

    /// Stored beside the payload so SQL can filter by kind without decoding.
    public var discriminator: String {
        switch self {
        case .runStarted: "runStarted"
        case .toolUse: "toolUse"
        case .toolResult: "toolResult"
        case .assistantText: "assistantText"
        case .waiting: "waiting"
        case .permission: "permission"
        case .runEnded: "runEnded"
        }
    }

    /// Its own column so the per-run cap drops a call and its result together (an orphaned result replays as an error).
    public var toolUseID: String? {
        switch self {
        case let .toolUse(id, _, _, _, _): id.isEmpty ? nil : id
        case let .toolResult(id, _, _): id.isEmpty ? nil : id
        case let .waiting(id, _, _): id.isEmpty ? nil : id
        case .runStarted, .assistantText, .permission, .runEnded: nil
        }
    }
}

public struct ActivityAppend: Sendable, Equatable {
    public let boardID: UUID
    public let sessionID: String
    public let runID: UUID
    /// Stored on every row so a restore never re-derives it from a run it may no longer have.
    public let islandID: String
    public let at: Date
    public let fact: ActivityFact

    public init(boardID: UUID, sessionID: String, runID: UUID, islandID: String,
                at: Date, fact: ActivityFact) {
        self.boardID = boardID
        self.sessionID = sessionID
        self.runID = runID
        self.islandID = islandID
        self.at = at
        self.fact = fact
    }
}

public struct ActivityRecord: Sendable, Equatable {
    public let runID: UUID
    public let islandID: String
    public let at: Date
    public let fact: ActivityFact

    public init(runID: UUID, islandID: String, at: Date, fact: ActivityFact) {
        self.runID = runID
        self.islandID = islandID
        self.at = at
        self.fact = fact
    }
}

/// One run folded from its first and last rows.
public struct ActivityRun: Sendable, Equatable {
    public let runID: UUID
    public let boardID: UUID
    public let sessionID: String
    public let islandID: String
    public let brief: String
    public let verb: LookupVerb
    public let cwd: String
    public let startedAt: Date
    /// The end, or the last thing seen for a run that never ended.
    public let lastAt: Date
    /// `nil` when Canvas quit while it ran.
    public let rule: String?
    /// Empty when unended.
    public let outcome: String
    /// Nil for a run recorded before the note was kept.
    public let result: ResultDestination?

    public init(runID: UUID, boardID: UUID, sessionID: String, islandID: String, brief: String,
                verb: LookupVerb, cwd: String, startedAt: Date, lastAt: Date,
                rule: String?, outcome: String, result: ResultDestination? = nil) {
        self.runID = runID
        self.boardID = boardID
        self.sessionID = sessionID
        self.islandID = islandID
        self.brief = brief
        self.verb = verb
        self.cwd = cwd
        self.startedAt = startedAt
        self.lastAt = lastAt
        self.rule = rule
        self.outcome = outcome
        self.result = result
    }

    public var isTerminal: Bool { rule != nil }
}

/// Implemented by `JournalKit`. Separate from `events`, which is replayed whole at board open and never purged.
public protocol BoardActivityLedger: Sendable {
    /// One transaction, then the per-run cap. Batched because `ActivityRecorder` coalesces behind the push throttle.
    func record(_ appends: [ActivityAppend]) throws

    /// Oldest first.
    func runs(boardID: UUID) throws -> [ActivityRun]

    /// Oldest first, the replay order.
    func events(runID: UUID) throws -> [ActivityRecord]

    /// Only called when a board is deleted.
    func purge(boardID: UUID) throws
}
