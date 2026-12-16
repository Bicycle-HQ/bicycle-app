import Foundation

/// One lookup, as the pane shows it. `id` is Canvas's run id; see `sessionID`.
public struct WorkRun: Identifiable, Sendable, Equatable, Codable {
    /// How long a finished lookup stays worth mentioning; after this the answer is read from history.
    public static let answeredWindow: TimeInterval = 5 * 60

    public enum State: Sendable, Equatable {
        case queued
        case running
        case answered(LookupAnswer)
        /// A sentence. See `LookupFailure.spokenReason`.
        case failed(String)
        case cancelled

        public var isTerminal: Bool {
            switch self {
            case .queued, .running: false
            case .answered, .failed, .cancelled: true
            }
        }
    }

    /// Who asked. `.person` mints a working island; `.author`'s answer goes only back to authoring.
    public enum Purpose: String, Sendable, Equatable, Codable {
        case person, author
    }

    public let id: UUID
    public let brief: String
    /// The request before board-context augmentation; concurrent dispatch identity uses this.
    public var originalRequestBrief: String = ""
    /// The request without board context; the full brief for a run that kept none.
    public var requestBrief: String { originalRequestBrief.isEmpty ? brief : originalRequestBrief }
    /// A run that makes its board's worktree moves into it at launch.
    public var cwd: String
    public let parentSessionID: String?
    /// The task session this run resumes (Claude session, Codex thread); nil for a fresh or forked run.
    public var resumeID: String? = nil
    /// A private same-harness history fork; does not own the source writer.
    public var forkSessionID: String? = nil
    /// Decides `sessionID`. `.none` for a restored run.
    public var resumeModel: ResumeModel = .none
    public let verb: LookupVerb
    public let scope: ConversationScope
    public let startedAt: Date
    public var state: State
    public var finishedAt: Date?
    /// Never set now (deep runs have no time limit); kept so older journalled runs still read as timed out.
    public var stoppedAtLimit = false

    /// `nil` while queued or running. Read so a failed or timed-out run is never shown as done.
    public var outcome: TurnLedger.State? {
        switch state {
        case .queued, .running: nil
        case .answered: .done
        case .failed: stoppedAtLimit ? .timedOut : .failed
        case .cancelled: .cancelled
        }
    }
    /// Stored on the run because defaults can change while it runs.
    public var model: String? = nil
    public var reasoningEffort: ReasoningEffort = .modelDefault
    /// What harness defaults resolved to at launch. Shown instead of "Default"; never sent back as a flag.
    public var effectiveModel: String? = nil
    public var effectiveEffort: String? = nil
    /// Fixed at creation. A typed run's answer, failure and questions go to the transcript, never out loud.
    public var lane: TurnLane = .spoken
    /// One short sentence per interesting stream line, oldest first, capped at `maxActivityLines`.
    public var activity: [String] = []

    /// Every raw stream event, oldest first, capped at `maxEvents` for the same reason.
    public var events: [AgentStreamEvent] = []

    /// What git shows the run changed and the tests it ran, measured at the end. `nil` while running or outside git.
    public var measured: RunMeasurement? = nil

    /// The island whose page was clicked to start this run: where its working island hangs, not where its answer goes.
    public var originIslandID: String? = nil

    /// Two short lines from the voice model on what this person knows. `nil` on a board's first question and restored runs.
    public var reader: String? = nil

    /// How they asked to understand it, in their words. Same lifetime as `reader`.
    public var form: DispatchForm? = nil
    public var said: String? = nil
    /// Jev's presentation answers for the turn, told to the run's island author. Same lifetime as `reader`.
    public var presentation: JevAnswers.Presentation? = nil
    /// The islands of the board task the turn joined, oldest first; their pack is the run's when Jev names none.
    public var joinedTaskIslands: [String] = []

    /// Unmarked runs are the person's.
    public var purpose: Purpose = .person

    /// The agent brief still being composed when the run is minted; the launch awaits it and falls back to `brief`.
    public var agentBrief: String? = nil
    /// Nil until launch, and for a run sent with `brief` itself.
    public var deliveredBrief: String? = nil
    /// A run started with no task opens its own.
    public var taskID: UUID = UUID()
    /// The answer reached the board: its island landed or a skill took it. Journaled, so it survives a quit.
    public var delivered = false
    public var result: ResultDestination

    /// Every stored field except `agentBrief` (a live `Task`), `presentation` and `joinedTaskIslands` (in-process).
    enum CodingKeys: String, CodingKey {
        case id, brief, originalRequestBrief, cwd, parentSessionID
        case resumeID, forkSessionID, resumeModel, verb, scope, startedAt, state, finishedAt, stoppedAtLimit
        case model, reasoningEffort, effectiveModel, effectiveEffort, lane, activity, events, originIslandID
        case reader, form, said, purpose, deliveredBrief, taskID, measured, delivered, result
    }

    /// The person's words in an agent brief (`TaskBrief`), joined. Nil when absent.
    public static func taskStatement(in brief: String) -> String? {
        let words = BrainstormDoc.parse(brief).first { $0.heading == TaskBrief.wordsHeading }?.body
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\u{201C}\u{201D}")) }
            .joined(separator: " ")
        return words?.isEmpty == false ? words : nil
    }

    public var latestActivity: String? { activity.last }

    /// The session this run resumed when the harness keeps the id, else the run id.
    public var sessionID: String {
        (resumeModel == .pinnedAtStart ? resumeID : nil) ?? id.uuidString.lowercased()
    }

    /// Spelled out so CanvasCore can call it across the module boundary.
    public init(id: UUID, brief: String,
                 originalRequestBrief: String = "", cwd: String, parentSessionID: String?,
                 resumeID: String? = nil, forkSessionID: String? = nil, resumeModel: ResumeModel = .none, verb: LookupVerb,
                 scope: ConversationScope, startedAt: Date, state: State, finishedAt: Date? = nil,
                 model: String? = nil, reasoningEffort: ReasoningEffort = .modelDefault,
                 lane: TurnLane = .spoken, activity: [String] = [], events: [AgentStreamEvent] = [],
                 originIslandID: String? = nil, result: ResultDestination = ResultDestination(),
                 reader: String? = nil,
                 form: DispatchForm? = nil, said: String? = nil, purpose: Purpose = .person,
                 agentBrief: String? = nil, deliveredBrief: String? = nil,
                 taskID: UUID = UUID()) {
        self.id = id
        self.brief = brief
        self.originalRequestBrief = originalRequestBrief
        self.cwd = cwd
        self.parentSessionID = parentSessionID
        self.resumeID = resumeID
        self.forkSessionID = forkSessionID
        self.resumeModel = resumeModel
        self.verb = verb
        self.scope = scope
        self.startedAt = startedAt
        self.state = state
        self.finishedAt = finishedAt
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.lane = lane
        self.activity = activity
        self.events = events
        self.originIslandID = originIslandID
        // Named once, here, by the first clause of the person's words in the brief the agent is sent.
        var result = result
        result.name = BoardTask.provisionalLabel(from: Self.taskStatement(in: agentBrief ?? brief) ?? brief)
        self.result = result
        self.reader = reader
        self.form = form
        self.said = said
        self.purpose = purpose
        self.agentBrief = agentBrief
        self.deliveredBrief = deliveredBrief
        self.taskID = taskID
    }
}

/// Where a run's answer goes and what it is called. Written once, when the run is created.
public struct ResultDestination: Sendable, Equatable, Codable {
    public var name = ""
    /// The island and block the answer amends; for an author's run, the island that asked. Nil draws a new island.
    public var amends: Address?
    /// The task's working island a later phase writes into instead of minting its own.
    public var continues: String?
    /// The task's earlier island a new working island hangs off.
    public var hangsOff: String?
    /// The card (Show) that shows the result instead of a working island.
    public var card: SurfaceID?

    public init(amends: Address? = nil, continues: String? = nil, hangsOff: String? = nil) {
        self.amends = amends
        self.continues = continues
        self.hangsOff = hangsOff
    }
}

// The working island's two names for a run, shared by Work and `WorkingIslandDriver`.
extension WorkRun {
    /// What a restored, never-finished run's card says.
    public static let quitReason = "ended when Canvas quit"

    /// `"working-<runID lowercased>"`. A later phase of a skill run writes into the first run's card.
    public static func workingIslandID(for run: WorkRun) -> String {
        run.result.continues ?? workingIslandID(runID: run.id)
    }

    public static func workingIslandID(runID: UUID) -> String {
        PresentationSkillRegistry.shared.skillRunCard(forRun: runID) ?? "working-\(runID.uuidString.lowercased())"
    }

    /// The island the run works on, where its questions to the person are shown: the person's run's working island.
    public var workIslandID: String? {
        purpose == .person ? Self.workingIslandID(for: self) : originIslandID ?? result.amends?.surface
    }
}
