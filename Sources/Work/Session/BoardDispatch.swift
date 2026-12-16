import Base
import Foundation

/// What a skill gives the board for a background job. The board builds the brief, picks the agent and owns the run.
public struct BoardJob: Sendable {
    public var boardID: UUID
    /// The person's exact words.
    public var words: [String]
    /// The island the work is about.
    public var islandID: String?
    /// The skill's job, in one line.
    public var job: String?
    /// The skill's own section for the job, from its pack; it sits just before the job line.
    public var howTo: String?
    /// What the run is called when no person spoke; nil uses the job line.
    public var title: String?
    /// `.author` runs mint no working island and say nothing.
    public var purpose: WorkRun.Purpose
    /// Canvas's own lookup on the person's behalf (recall): shown like the person's, but a helper to the session.
    public var helper = false
    /// False keeps the run read-only; nil leaves it to the turn's answers.
    public var writes: Bool?
    public var lane: TurnLane
    /// Lines the board adds to its open views for this job only.
    public var views: [String]
    /// The agent a route chose; nil runs the board's agent.
    public var verb: LookupVerb?
    /// The model and effort chosen for this run only; nil uses the settings.
    public var choice: DispatchChoice?
    /// A folder of the job's own, such as a mockup's worktree, where it starts a new session; nil works in the board's folder.
    public var cwd: String?
    /// The person's own request as the turn shaped it; nil for a skill's job.
    public var turn: Turn?
    /// A job that must judge the work alone. It starts a new session whatever the board recorded, and its brief
    /// leaves out what agents said, so it never sees their decisions or reasoning.
    public var independent = false

    /// What a person's turn decided about its request.
    public struct Turn: Sendable {
        /// Text the person reviewed, or the turn built with `SessionManager.brief(for:)`; sent as it stands.
        public var brief: String?
        public var originIslandID: String?
        public var subjectBlockID: String?
        public var reader: String?
        public var form: DispatchForm?
        public var said: String?
        public var presentation: JevAnswers.Presentation?
        /// Set for a reroute or a workflow step; nil opens a new task.
        public var taskID: UUID?
        public var boardTaskID: UUID?
        public var notepadOutput = false
        /// The turn this run serves; its open work asks close when the run starts.
        public var op: UUID?

        public init(brief: String? = nil) {
            self.brief = brief
        }
    }

    /// Only the person's own request continues the session the board was made from.
    public var personsRequest: Bool { purpose == .person && !helper }

    public init(boardID: UUID, words: [String], islandID: String? = nil, job: String? = nil, howTo: String? = nil,
                title: String? = nil, purpose: WorkRun.Purpose = .person, writes: Bool? = nil, lane: TurnLane = .spoken,
                views: [String] = [], verb: LookupVerb? = nil, choice: DispatchChoice? = nil, cwd: String? = nil,
                turn: Turn? = nil) {
        self.boardID = boardID
        self.words = words
        self.islandID = islandID
        self.job = job
        self.howTo = howTo
        self.title = title
        self.purpose = purpose
        self.writes = writes
        self.lane = lane
        self.views = views
        self.verb = verb
        self.choice = choice
        self.cwd = cwd
        self.turn = turn
    }
}

extension SessionManager {
    /// The one brief builder: the board's half, the person's words and the skill's job line.
    public func brief(for job: BoardJob) -> String {
        var board = agentBriefBoard(boardID: job.boardID, islandID: job.islandID, views: job.views)
        if job.independent { board.conversation.removeAll { $0.speaker == .agent } }
        return TaskBrief(turn: TurnInput(words: job.words, op: job.turn?.op), job: job.job, howTo: job.howTo,
                         board: board).text
    }

    /// The one entry background work launches through. Nil when the board is gone.
    @discardableResult
    public func run(_ job: BoardJob, slides: SlidesRoute? = nil) -> WorkRun? {
        guard let board = boards.first(where: { $0.id == job.boardID }) else { return nil }
        var presentation = job.turn?.presentation
        if let writes = job.writes {
            presentation = presentation ?? JevAnswers.Presentation()
            presentation?.changesProject = writes ? 1 : 0
        }
        let turn = job.turn ?? BoardJob.Turn()
        if let op = turn.op { TurnRecords.workStarted(op: op, source: job.lane == .typed ? .typed : .speech) }
        // A skill's own question titles the run when no person spoke.
        let title = job.words.isEmpty ? job.title ?? job.job ?? "" : job.words.joined(separator: " ")
        return lookUp(title, verb: job.verb ?? lookupVerb(for: board),
                      from: typedTurnSession(for: board), choice: job.choice,
                      originIslandID: turn.originIslandID,
                      subjectIslandID: job.islandID, subjectBlockID: turn.subjectBlockID, purpose: job.purpose,
                      reader: turn.reader, form: turn.form, said: turn.said, presentation: presentation,
                      agentBrief: turn.brief ?? brief(for: job), lane: job.lane, taskID: turn.taskID,
                      boardTaskID: turn.boardTaskID, notepadOutput: turn.notepadOutput, slides: slides, cwd: job.cwd,
                      freshSession: job.independent || job.cwd != nil, personsRequest: job.personsRequest)
    }
}
