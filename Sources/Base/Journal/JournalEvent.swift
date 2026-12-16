import Foundation

/// One append-only ledger entry; dispatches, cards and history are views folded from these.
public struct JournalEvent: Codable, Sendable, Equatable, Identifiable {
    /// Assigned by the store on append; `nil` marks an unappended event.
    public var id: Int64?
    public let at: Date
    /// The axis the coordinator, sidebar, Stop-hook correlation and cards view are keyed on.
    public let sessionID: String
    /// `nil` for a session discovered in a terminal with no board; its history still belongs in the ledger.
    public let boardID: UUID?
    public let kind: Kind

    public init(id: Int64? = nil, at: Date = Date(), sessionID: String, boardID: UUID? = nil, kind: Kind) {
        self.id = id
        self.at = at
        self.sessionID = sessionID
        self.boardID = boardID
        self.kind = kind
    }

    public enum Kind: Codable, Sendable, Equatable {
        // ── Dispatch lifecycle ─────────────────────────────────────────
        /// Written before the socket write or spawn, so a crash in between leaves a record.
        case dispatchSent(token: String, brief: String, transcriptOffset: UInt64)
        /// Correlated by turn identity (`promptId`), never by session or text; see `DispatchTracker`.
        case correlated(token: String, cardID: UUID, promptID: String, window: TurnWindow)
        case dispatchAbandoned(token: String, reason: String)

        // ── Card lifecycle — the events the cards view folds ───────────
        /// Carries everything `OutcomeCard.init` needs, so the cards view folds without joins.
        case extractionStarted(cardID: UUID, repoPath: String, sessionName: String,
                               briefExcerpt: String, window: TurnWindow, dispatchedAt: Date, stoppedAt: Date)
        case digestReady(cardID: UUID, digest: Digest, truncated: Bool)
        case extractionFailed(cardID: UUID, failure: ExtractionFailure)
        case extractionInterrupted(cardID: UUID, reason: String)
        case factsRecorded(cardID: UUID)
        case factsAbandoned(cardID: UUID)

        // ── Conversation, read back on resume ─────────────────────────
        /// `islands`: on a Canvas reply, the islands it cued, first mention first, once each. Optional so older rows decode.
        case turn(speaker: Speaker, text: String, islands: [String]? = nil)
        /// Append-only revisions of one provisional spoken message; readers fold the latest text into its row.
        case spokenUserTurn(id: UUID, text: String)
        case conversationEnded(by: Speaker)
        /// A reply the person talked over. `heard` is the played prefix; `by` is the interrupting partial ("" when wordless).
        case interrupted(heard: String, by: String)
        /// Regenerated from all turns each time; see `ConversationLedger`.
        case conversationSummary(ConversationSummary)

        // ── Lookups: the one-off headless fork ─────────────────────────
        /// Written before spawn. `runID` is the child's pinned session id; `sessionID`/`boardID` are the asking conversation's.
        case lookupStarted(runID: UUID, brief: String, cwd: String, parentSessionID: String?, verb: LookupVerb)
        /// `facts` and `terms` feed the island author; `answerJSON` lets a relaunch land the island.
        /// Optional: older rows lack the keys, and a non-optional would quarantine the whole history.
        case lookupAnswered(runID: UUID, spoken: String, detail: String, costUSD: Double?,
                            facts: String? = nil, terms: [LookupTerm]? = nil, answerJSON: String? = nil)
        /// The answer reached the board: its island landed or a skill took it.
        case lookupDelivered(runID: UUID)
        /// A sentence, never a code.
        case lookupFailed(runID: UUID, reason: String)
        case lookupCancelled(runID: UUID)
        /// The run asked the person; `questionJSON` is the whole `AgentQuestion`, so a relaunch shows it again.
        case lookupAsked(runID: UUID, questionJSON: String)
        /// The question is closed: answered, or dropped with its cancelled task.
        case lookupQuestionAnswered(runID: UUID, questionID: String)

        // ── Turn records ───────────────────────────────────────────────
        /// `json` is the whole `TurnRecord` without its outcomes; a later row for the same op replaces it.
        case turnRecorded(op: UUID, json: String)
        /// `json` is one `TurnRecord.Outcome`.
        case turnOutcome(op: UUID, part: String, json: String)

        // ── The board's skill sessions ─────────────────────────────────
        /// `json` is the whole session of `pack` (`BoardSession`); the board's last row per pack wins. `nil`: closed.
        case boardSessionSaved(pack: String, json: String?)

        // ── Canvas objects ─────────────────────────────────────────────
        /// `objectJSON` is opaque; decoding it into a typed object is the fold's job.
        case canvasObjectCreated(CanvasEventPayload)
        case canvasObjectUpdated(CanvasEventPayload)
        case canvasObjectDeleted(CanvasEventPayload)

        // ── Comprehension signals ──────────────────────────────────────
        /// `signalCase` is a string because the set of signals is still moving; `repoPath` is optional so older rows decode.
        case comprehensionSignal(anchorKind: String, anchorID: String, signalCase: String,
                                 detail: String?, repoPath: String? = nil)

        // ── A prediction the reader committed to ───────────────────────
        /// A pick in a `Reveal` prediction, with the question verbatim so the check can ask it again. `runID`: the source lookup.
        case guess(islandID: String, statementID: String, question: String,
                   choice: String, correct: Bool, runID: UUID? = nil)

        // ── Deleting a board ───────────────────────────────────────────
        /// Tombstone for `boardID`, committed before the purge so a crash in between still reads as deleted.
        case boardDeleted

        // ── Integrity ──────────────────────────────────────────────────
        /// A row that would not decode. Kept, never deleted; the fold marks its card degraded.
        case quarantined(originalID: Int64, cardID: UUID?, detail: String)
    }

    public enum Speaker: String, Codable, Sendable, Equatable {
        case user, canvas, agent
    }
}

/// A canvas object's snapshot as opaque JSON; a fold decodes it.
public struct CanvasEventPayload: Codable, Sendable, Equatable {
    public let objectID: String
    public let objectJSON: String
    public let revision: Int
    public let author: String

    public init(objectID: String, objectJSON: String, revision: Int, author: String) {
        self.objectID = objectID
        self.objectJSON = objectJSON
        self.revision = revision
        self.author = author
    }
}

extension JournalEvent.Kind {
    public var cardID: UUID? {
        switch self {
        case let .correlated(_, id, _, _), let .extractionStarted(id, _, _, _, _, _, _),
             let .digestReady(id, _, _), let .extractionFailed(id, _), let .extractionInterrupted(id, _),
             let .factsRecorded(id), let .factsAbandoned(id):
            id
        case let .quarantined(_, id, _):
            id
        case .dispatchSent, .dispatchAbandoned, .turn, .spokenUserTurn, .conversationEnded, .interrupted,
             .conversationSummary,
             .lookupStarted, .lookupAnswered, .lookupDelivered, .lookupFailed, .lookupCancelled,
             .lookupAsked, .lookupQuestionAnswered, .turnRecorded, .turnOutcome, .boardSessionSaved,
             .canvasObjectCreated, .canvasObjectUpdated, .canvasObjectDeleted, .comprehensionSignal,
             .guess, .boardDeleted:
            nil
        }
    }
}
