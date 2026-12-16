import Base
import Runtime
import KnowledgeBase
import Foundation
import VoiceTurn

/// A brief a human agreed to; the only thing that can be dispatched. `init` is `fileprivate`, so only
/// `DispatchSink.process` (reached by a `DispatchFrame` from `ConfirmationGate`) can mint one.
public struct ConfirmedBrief: Sendable, Equatable {
    public let reviewedDocument: Bool
    public let operationID: UUID?
    /// Trimmed and non-empty.
    public let brief: String
    /// For this request only; never a board setting.
    public let backgroundRoute: BackgroundRoutePreference?
    public let kind: DispatchKind
    public let originIslandID: String?
    /// The document and block this brief is about; nil for an unanchored turn.
    public let subjectIslandID: String?
    public let subjectBlockID: String?
    /// Who is asking, from the voice model; nil on a board's first question.
    public let reader: String?
    public let form: DispatchForm?
    public let said: String?
    /// The agent's brief, possibly still being composed. `brief` stays the person's words and titles the task.
    public let agentBrief: String?
    public let utterance: String?
    public let taskProposal: TaskProposal?
    /// Nil when the model made the call itself or the brief was already reviewed.
    public let review: BriefReviewSignals?
    public let presentation: JevAnswers.Presentation?
    /// The run joins this board task, not the board's latest. Read from `TurnRecord.Run.boardTaskID`;
    /// a reviewed brief keeps its own.
    public let boardTaskID: UUID?
    public let notepadOutput: Bool
    /// 1 is a plain run.
    public let iterations: Int

    fileprivate init(confirmed brief: String, kind: DispatchKind,
                     originIslandID: String?,
                     subjectIslandID: String?, subjectBlockID: String?,
                     reader: String?, form: DispatchForm?, said: String?,
                     backgroundRoute: BackgroundRoutePreference?,
                     operationID: UUID? = nil,
                     agentBrief: String? = nil,
                     utterance: String? = nil, taskProposal: TaskProposal? = nil,
                     review: BriefReviewSignals? = nil, reviewedDocument: Bool = false,
                     presentation: JevAnswers.Presentation? = nil,
                     boardTaskID: UUID? = nil, notepadOutput: Bool = false, iterations: Int = 1) {
        self.boardTaskID = boardTaskID
        self.notepadOutput = notepadOutput
        self.iterations = iterations
        self.presentation = presentation
        self.reviewedDocument = reviewedDocument
        self.review = review
        self.utterance = utterance
        self.taskProposal = taskProposal
        self.brief = brief
        self.operationID = operationID
        self.agentBrief = agentBrief
        self.backgroundRoute = backgroundRoute
        self.kind = kind
        self.originIslandID = originIslandID
        self.subjectIslandID = subjectIslandID
        self.subjectBlockID = subjectBlockID
        self.reader = reader
        self.form = form
        self.said = said
    }

    /// Send freezes exactly the visible document text. It keeps the staged turn's id, which the run takes as its
    /// task id, so whatever waits on that run (the agent-run card) still finds it.
    public static func reviewed(markdown: String, original: ConfirmedBrief? = nil,
                                persisted: EditableBriefOrigin? = nil) -> ConfirmedBrief? {
        let operationID = original?.operationID ?? persisted?.request ?? UUID()
        let text = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return Self(confirmed: text, kind: original?.kind ?? persisted?.kind ?? .work,
                    originIslandID: original?.originIslandID ?? persisted?.parent,
                    subjectIslandID: original?.subjectIslandID ?? persisted?.subject,
                    subjectBlockID: original?.subjectBlockID ?? persisted?.subjectBlock, reader: original?.reader,
                    form: original?.form, said: original?.said,
                    backgroundRoute: original?.backgroundRoute ?? persisted?.route,
                    operationID: operationID, agentBrief: text, taskProposal: .open,
                    reviewedDocument: true, presentation: original?.presentation,
                    boardTaskID: original?.boardTaskID ?? persisted?.boardTask,
                    notepadOutput: original?.notepadOutput ?? persisted?.notepadOutput ?? false,
                    iterations: original?.iterations ?? persisted?.iterations ?? 1)
    }

}
// Sits before the chunker so a barge-in flush cannot delete a confirmed dispatch.
public actor DispatchSink: FrameProcessor {
    public nonisolated static let briefReviewNotice = "The brief is on the board. You can edit it, then choose Send to agent."
    static let silentDispatchConfirmation = "Okay, I've sent that to the session."

    /// Differs from the asked wording so the person can tell a skipped question from a missed one.
    static let unaskedDispatchConfirmation =
        "I've sent that to the session without asking."

    /// Said only after a click on Send; a spoken yes already had its answer.
    public nonisolated static let dispatchHandOffAcknowledgement =
        "I'll come back when the agent is done."

    private let dispatcher: any VoiceDispatching
    private let history: (any ConversationHistoryReading)?

    /// The reply streamed this turn, reset at its start and end; decides whether a successful cancel
    /// still needs a spoken receipt.
    private var replyThisTurn = ""

    /// The board's conversation and open views; the notepad is a view only when the turn asked for it.
    private let briefBoard: (@Sendable (_ usesNotepad: Bool, _ islandID: String?) async -> TaskBrief.Board)?

    /// Unset, the request is traced and dropped.
    public typealias Presenter = @Sendable (PresentationRequest, [ConversationMessage]) async -> Void

    private let islandPresenter: Presenter?
    private let whiteboardPresenter: Presenter?
    private let trace: @Sendable (String) -> Void

    public init(dispatcher: any VoiceDispatching, history: (any ConversationHistoryReading)? = nil,
                briefBoard: (@Sendable (_ usesNotepad: Bool, _ islandID: String?) async -> TaskBrief.Board)? = nil,
                islandPresenter: Presenter? = nil,
                whiteboardPresenter: Presenter? = nil,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.dispatcher = dispatcher
        self.history = history
        self.briefBoard = briefBoard
        self.islandPresenter = islandPresenter
        self.whiteboardPresenter = whiteboardPresenter
        self.trace = trace
    }

    /// Nothing is spoken: the voice already said the gist.
    private func present(_ request: PresentationRequest) async {
        await Self.present(request, island: islandPresenter, whiteboard: whiteboardPresenter, history: history,
                           trace: trace, step: "dispatch",
                           reason: "frames ahead of it in the nodes between llm and dispatch")
    }

    /// Called by `LLMProcessor` outside the frame queue, where islands waited 2–7 s behind text frames.
    public static func directPresenter(island: Presenter?, whiteboard: Presenter?,
                                       history: (any ConversationHistoryReading)?,
                                       trace: @escaping @Sendable (String) -> Void = { Trace.line($0) })
        -> @Sendable (PresentationRequest) async -> Void {
        { request in
            await present(request, island: island, whiteboard: whiteboard, history: history, trace: trace,
                          step: "direct", reason: "handed straight to the presenter by the llm stage")
        }
    }

    private static func present(_ request: PresentationRequest, island: Presenter?, whiteboard: Presenter?,
                                history: (any ConversationHistoryReading)?, trace: @Sendable (String) -> Void,
                                step: String, reason: String) async {
        let presenter: Presenter?
        switch request.place {
        case .island: presenter = island
        case .whiteboardNamed, .whiteboardCollaborate: presenter = whiteboard
        }
        guard let presenter else {
            trace("presentation dropped place=\(request.place.rawValue) — no presenter")
            return
        }
        if request.place == .island {
            IslandQueueClock.mark(request.operationID, step: step, reason: reason)
        }
        trace("presentation place=\(request.place.rawValue) placement=\(request.placement?.traceName ?? "none") "
              + "question=\(request.question.prefix(60))")
        let turns = await history?.messages ?? []
        if request.place == .island {
            IslandQueueClock.mark(request.operationID, step: "history", reason: "conversation history read")
        }
        await presenter(request, turns)
    }

    /// A loop's send is its shown brief doc as it stands, with the board conversation taken again at Send.
    private func agentBrief(_ dispatch: DispatchFrame, brief: String) async -> String {
        var board = await briefBoard?(dispatch.usesNotepad, dispatch.subjectIslandID ?? dispatch.originIslandID)
            ?? TaskBrief.Board()
        // The words are what the person said; the voice's brief follows them as its reading.
        let turn = TurnInput(words: [dispatch.heldRequest, dispatch.utterance ?? brief].compactMap { $0 },
                             op: dispatch.operationID)
        if dispatch.presentation?.approvedBuild == true {
            return TaskBrief.retakingConversation(brief, from: board, attachments: turn.attachments)
        }
        if let drawn = dispatch.screenContext { board.views.append(drawn) }
        return TaskBrief(turn: turn, reading: dispatch.utterance == nil ? nil : brief, board: board).text
    }

    /// Async so the app records the dispatch token on the main actor before the socket write.
    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        // Watched, never consumed: the reply text arrives before the gate's control frame.
        if frame is LLMResponseStartFrame || frame is LLMResponseEndFrame { replyThisTurn = "" }
        if let delta = frame as? LLMTextFrame { replyThisTurn += delta.delta }

        if let cancellation = frame as? BackgroundTaskCancellationFrame {
            let quiet = replyThisTurn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            do {
                try await dispatcher.cancelBackgroundTask(
                    named: cancellation.target, quietTurn: quiet,
                    operationID: cancellation.operationID)
            } catch {
                await push(OutcomeFrame(outcome: .failed(
                    "Could not stop that background task: \(error.localizedDescription)"
                )))
            }
            return .consumed
        }
        if let reroute = frame as? BackgroundTaskRerouteFrame {
            do {
                try await dispatcher.rerouteBackgroundTask(
                    task: reroute.task, to: reroute.route, operationID: reroute.operationID)
            } catch {
                await push(OutcomeFrame(outcome: .failed(
                    "Could not move that background task: \(error.localizedDescription)"
                )))
            }
            return .consumed
        }
        if let browser = frame as? BrowserTabOpenFrame {
            do {
                try await dispatcher.openBrowserTab(site: browser.site)
            } catch {
                await push(OutcomeFrame(outcome: .failed(
                    "Could not open a browser tab: \(error.localizedDescription)"
                )))
            }
            return .consumed
        }
        if let presentation = frame as? PresentationRequestFrame {
            await present(presentation.request)
            return .consumed
        }
        guard let dispatch = frame as? DispatchFrame else { return .pass }
        let op = dispatch.operationID?.uuidString ?? "none"
        trace("dispatch sink received op=\(op) kind=\(dispatch.kind) askedFirst=\(dispatch.askedFirst) "
              + "review=\(dispatch.review != nil)")

        let brief = dispatch.brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !brief.isEmpty else {
            trace("dispatch sink empty brief op=\(op)")
            // Backstop before the socket write; also why `ConfirmedBrief` can promise non-empty.
            await push(OutcomeFrame(outcome: .failed(
                "Didn't act on that — \(VoiceReply.emptyBriefRefusal)."
            )))
            return .consumed
        }

        let opensEmpty = dispatch.review?.opensEmpty == true
        trace("dispatch sink agent brief start op=\(op) opensEmpty=\(opensEmpty)")
        let briefStart = Date()
        let agentBrief = opensEmpty ? nil : await agentBrief(dispatch, brief: brief)
        trace("dispatch sink agent brief done op=\(op) ms=\(Int(Date().timeIntervalSince(briefStart) * 1000)) "
              + "chars=\(agentBrief?.count ?? 0)")
        do {
            trace("dispatch sink calling dispatcher op=\(op) dispatcher=\(type(of: dispatcher))")
            // The one mint. Keep `ConfirmedBrief(confirmed:` on one line: `DispatchSealTests` scans source for it.
            let disposition = try await dispatcher.dispatchDisposition(ConfirmedBrief(confirmed: brief,
                                                                                        kind: dispatch.kind,
                                                                                        originIslandID: dispatch.originIslandID,
                                                                                        subjectIslandID: dispatch.subjectIslandID,
                                                                                        subjectBlockID: dispatch.subjectBlockID,
                                                                                        reader: dispatch.reader,
                                                                                        form: dispatch.form,
                                                                                        said: dispatch.said,
                                                                                        backgroundRoute: dispatch.backgroundRoute,
                                                                                        operationID: dispatch.operationID,
                                                                                        agentBrief: agentBrief,
                                                                                        utterance: dispatch.utterance,
                                                                                        taskProposal: dispatch.taskProposal,
                                                                                        review: dispatch.review,
                                                                                        presentation: dispatch.presentation,
                                                                                        boardTaskID: dispatch.operationID.flatMap(TurnRecords.record(for:))?.run.boardTaskID,
                                                                                        notepadOutput: dispatch.notepadOutput,
                                                                                        iterations: dispatch.iterations))
            trace("dispatch sink disposition op=\(op) result=\(disposition)")
            if disposition == .awaitingBriefReview {
                // An unclear request's turn already asked; the notice would cut it off.
                let unclear = dispatch.review?.unclear == true
                await push(OutcomeFrame(outcome: .dispatched(
                    brief: brief, spoken: unclear ? "" : Self.briefReviewNotice,
                    announces: unclear ? .append : .replace)))
                return .consumed
            }
            // Joined running work or went to the open task; no agent started.
            if disposition == .alreadyInFlight || disposition == .sentToOpenTask {
                await push(OutcomeFrame(outcome: .continuingExistingResearch(brief: brief)))
                return .consumed
            }
        } catch {
            trace("dispatch sink failed op=\(op) error=\(error.localizedDescription)")
            // Never swallowed: the person believes work has started.
            await push(OutcomeFrame(outcome: .failed(
                "Could not send that to the session: \(error.localizedDescription)"
            )))
            return .consumed
        }

        // Keys off `askedFirst`, not kind: a person who said yes is owed an answer. The unasked
        // line differs so a skipped question is distinguishable from a missed one.
        if dispatch.askedFirst {
            await push(OutcomeFrame(outcome: .dispatched(
                brief: brief, spoken: Self.silentDispatchConfirmation,
                announces: .replace
            )))
            return .consumed
        }

        // Nobody was asked: the controls appear without a stock hand-off sentence.
        if case .lookup = dispatch.kind {
            await push(OutcomeFrame(outcome: .dispatched(
                brief: brief, spoken: "",
                announces: .append
            )))
            return .consumed
        }

        await push(OutcomeFrame(outcome: .dispatched(
            brief: brief, spoken: Self.unaskedDispatchConfirmation,
            announces: .append
        )))
        return .consumed
    }
}
