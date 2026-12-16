import Base
import Foundation

/// What the dispatch sheet holds, spoken or typed. Fields are copied because only `ConfirmationGate` may mint a `ConfirmedBrief`.
package struct PendingDispatchBrief {
    /// Every line about the run is routed by this lane.
    package var lane: TurnLane = .spoken
    /// Stable across a sheet's lifetime.
    package let operationID: UUID
    package let brief: String
    package let originIslandID: String?
    package let subjectIslandID: String?
    package let subjectBlockID: String?
    package let reader: String?
    package let form: DispatchForm?
    package let said: String?
    package let presentation: JevAnswers.Presentation?
    /// A typed brief stays in the box until the dispatch goes out, so cancelling returns it.
    package let clearsBriefBox: Bool
    /// Possibly still being composed; `brief` stays the person's words and the title.
    package let agentBrief: String?
    /// A skill's job line; the board builds the brief around it and `brief` is only the title.
    package var job: String? = nil
    /// Set for a reroute; nil opens a new task.
    package var taskID: UUID? = nil
    /// Nil: the run's work task's, else the board's latest.
    package var boardTaskID: UUID? = nil
    package var notepadOutput = false
    /// The reply already said the hand-off line, so the route line is not said.
    package var replySaidHandOff = false
    /// A reroute and a typed brief are one.
    package var iterations = 1
    /// A named route kept while an iterated request shows the sheet; Send resolves it automatically.
    package var requestedRoute: BackgroundRouteRequest? = nil
    package init(_ confirmed: ConfirmedBrief) {
        iterations = confirmed.iterations
        boardTaskID = confirmed.boardTaskID
        // Signals carried from a ranked turn onto the model's own call are not a call Canvas built.
        replySaidHandOff = confirmed.review != nil && confirmed.review?.fromRankedTurn != true
            && !confirmed.reviewedDocument
        notepadOutput = confirmed.notepadOutput
        operationID = confirmed.operationID ?? UUID()
        brief = confirmed.brief
        agentBrief = confirmed.agentBrief
        originIslandID = confirmed.originIslandID
        subjectIslandID = confirmed.subjectIslandID
        subjectBlockID = confirmed.subjectBlockID
        reader = confirmed.reader
        form = confirmed.form
        said = confirmed.said
        presentation = confirmed.presentation
        clearsBriefBox = false
    }

    /// A reroute takes everything from the run, nothing from the sentence.
    /// `originalRequestBrief` avoids folding board context in twice.
    package init(rerouting run: WorkRun, operationID: UUID = UUID()) {
        self.operationID = operationID
        taskID = run.taskID
        brief = run.requestBrief
        // Same agent brief, so a reroute changes only the route.
        agentBrief = run.deliveredBrief ?? run.agentBrief
        originIslandID = run.originIslandID
        subjectIslandID = run.result.amends?.surface
        subjectBlockID = run.result.amends?.part
        reader = run.reader
        form = run.form
        said = run.said
        presentation = run.presentation
        clearsBriefBox = false
    }

    /// A typed brief carries no anchors; the board builds its brief at launch.
    package init(typed brief: String) {
        operationID = UUID()
        self.brief = brief
        agentBrief = nil
        originIslandID = nil
        subjectIslandID = nil
        subjectBlockID = nil
        reader = nil
        form = nil
        said = nil
        presentation = nil
        clearsBriefBox = true
    }

    /// The route line is not said: every step's route was confirmed on the plan sheet.
    /// `readOnly`: the step changes no project files, so it runs read-only.
    package init(workflowStep title: String, job: String, taskID: UUID, lane: TurnLane,
                 readOnly: Bool = false) {
        operationID = taskID
        brief = title
        self.job = job
        agentBrief = nil
        self.taskID = taskID
        self.lane = lane
        replySaidHandOff = true
        originIslandID = nil
        subjectIslandID = nil
        subjectBlockID = nil
        reader = nil
        form = nil
        said = nil
        if readOnly {
            var readOnlyPresentation = JevAnswers.Presentation()
            readOnlyPresentation.changesProject = 0
            presentation = readOnlyPresentation
        } else {
            presentation = nil
        }
        clearsBriefBox = false
    }

    /// The board job this request launches as.
    package func job(boardID: UUID, verb: LookupVerb, choice: DispatchChoice) -> BoardJob {
        var turn = BoardJob.Turn(brief: agentBrief)
        turn.originIslandID = originIslandID
        turn.subjectBlockID = subjectBlockID
        turn.reader = reader
        turn.form = form
        turn.said = said
        turn.presentation = presentation
        // The operation id joins a redelivered tool call to its run.
        turn.taskID = taskID ?? operationID
        turn.op = operationID
        turn.boardTaskID = boardTaskID
        turn.notepadOutput = notepadOutput
        return BoardJob(boardID: boardID, words: job == nil ? [brief] : [], islandID: subjectIslandID, job: job,
                        title: job == nil ? nil : brief, lane: lane, verb: verb, choice: choice, turn: turn)
    }

    package static func sameRequest(_ lhs: String, _ rhs: String) -> Bool {
        Self.normalized(lhs) == Self.normalized(rhs)
    }

    private static func normalized(_ brief: String) -> String {
        brief.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
