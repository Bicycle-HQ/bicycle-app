import Foundation

/// Where conversation turns are written and read back on resume. `scope` is the board id when attached, else the session id.
public protocol ConversationLedger: Sendable {
    func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws
    /// Defaults below to a plain turn, for doubles that do not keep islands.
    func recordReply(_ scope: ConversationScope, text: String, islandIDs: [String]) throws
    /// Revisions of one spoken user message share this logical identity.
    func recordSpokenUserTurn(_ scope: ConversationScope, id: UUID, text: String) throws
    func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws
    /// Defaults to a no-op below, for narrow test doubles.
    func recordInterrupted(_ scope: ConversationScope, heard: String, by: String) throws
    /// Oldest first; seeds the in-memory history on resume.
    func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage]
    /// Oldest first, for the summariser. A summary is always regenerated from raw turns.
    func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage]
    /// Oldest first, every turn at or after `since`. Defaults to none below, for doubles that keep no times.
    func turns(_ scope: ConversationScope, since: Date) throws -> [ConversationMessage]
    func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary?
    func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws
    /// Tokens after the latest summary's `coversThroughEventID` (all turns when none); the trigger's input.
    func unsummarisedTokens(_ scope: ConversationScope) throws -> Int
}

public extension ConversationLedger {
    func recordSpokenUserTurn(_ scope: ConversationScope, id: UUID, text: String) throws {
        try recordTurn(scope, speaker: .user, text: text)
    }
    func recordInterrupted(_ scope: ConversationScope, heard: String, by: String) throws {}
    func turns(_ scope: ConversationScope, since: Date) throws -> [ConversationMessage] { [] }
    func recordReply(_ scope: ConversationScope, text: String, islandIDs: [String]) throws {
        try recordTurn(scope, speaker: .canvas, text: text)
    }
}

extension ConversationMessage {
    /// Characters ÷ 4. Only decides when to summarise, where ±20% moves the trigger a few turns.
    public var estimatedTokens: Int { max(1, text.count / 4) }
}

/// Regenerated from the raw turns each time, never from the previous summary.
public struct ConversationSummary: Codable, Sendable, Equatable {
    public let text: String
    /// Turns after it are covered by `recentTurns` until the next regeneration.
    public let coversThroughEventID: Int64
    public let generatedAt: Date

    public init(text: String, coversThroughEventID: Int64, generatedAt: Date = Date()) {
        self.text = text
        self.coversThroughEventID = coversThroughEventID
        self.generatedAt = generatedAt
    }
}
