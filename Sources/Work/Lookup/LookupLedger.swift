import Base
import Runtime
import KnowledgeBase
import Foundation

/// Found at launch and closed with a sentence: the process was Canvas's child and is not coming back.
public struct OpenLookup: Sendable, Equatable {
    public let runID: UUID
    /// The conversation the question came from, not the child.
    public let sessionID: String
    public let boardID: UUID?
    public let brief: String
    public let cwd: String
    public let parentSessionID: String?
    public let verb: LookupVerb
    public let startedAt: Date

    public init(runID: UUID, sessionID: String, boardID: UUID?, brief: String, cwd: String,
                parentSessionID: String?, verb: LookupVerb, startedAt: Date) {
        self.runID = runID
        self.sessionID = sessionID
        self.boardID = boardID
        self.brief = brief
        self.cwd = cwd
        self.parentSessionID = parentSessionID
        self.verb = verb
        self.startedAt = startedAt
    }

    public var scope: ConversationScope {
        if let boardID { .board(id: boardID, sessionID: sessionID) } else { .session(id: sessionID) }
    }
}

/// Declared here so `LookupCoordinator` never knows SQLite exists; `JournalKit` implements it.
public protocol LookupLedger: Sendable {
    /// Called before the spawn, so a crash in between still leaves a record.
    func recordStarted(_ scope: ConversationScope, runID: UUID, brief: String, cwd: String, parentSessionID: String?, verb: LookupVerb) throws
    func recordAnswered(_ scope: ConversationScope, runID: UUID, answer: LookupAnswer) throws
    func recordFailed(_ scope: ConversationScope, runID: UUID, reason: String) throws
    func recordCancelled(_ scope: ConversationScope, runID: UUID) throws
    /// Across every session, oldest first.
    func openLookups() throws -> [OpenLookup]
    func recordDelivered(_ scope: ConversationScope, runID: UUID) throws
    /// Every answered run on the board, by run.
    func answers(boardID: UUID) throws -> [UUID: LedgerAnswer]
    func recordAsked(_ scope: ConversationScope, question: AgentQuestion) throws
    func recordQuestionAnswered(_ scope: ConversationScope, question: AgentQuestion) throws
    /// Asked and never closed, oldest first.
    func openQuestions(boardID: UUID) throws -> [AgentQuestion]
}

/// A ledger with no answers to keep (tests, headless tools).
extension LookupLedger {
    public func recordDelivered(_ scope: ConversationScope, runID: UUID) throws {}
    public func answers(boardID: UUID) throws -> [UUID: LedgerAnswer] { [:] }
    public func recordAsked(_ scope: ConversationScope, question: AgentQuestion) throws {}
    public func recordQuestionAnswered(_ scope: ConversationScope, question: AgentQuestion) throws {}
    public func openQuestions(boardID: UUID) throws -> [AgentQuestion] { [] }
}

public struct LedgerAnswer: Sendable, Equatable {
    public var answer: LookupAnswer
    public var delivered: Bool

    public init(answer: LookupAnswer, delivered: Bool) {
        self.answer = answer
        self.delivered = delivered
    }
}
