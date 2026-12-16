import Base
import RuntimeCore
import KnowledgeBase
import VoiceTurn
import Foundation

public protocol WhiteboardDrawing: Sendable {
    func draw(_ request: PresentationRequest) async -> UUID?
    /// The default reads `draw`, which never skips.
    func drawResult(_ request: PresentationRequest) async -> WhiteboardDrawResult
    /// An island walk gets one concrete example from the call a whiteboard walk makes, or word that there is no process.
    func example(_ request: PresentationRequest) async -> WalkExample?
}

extension WhiteboardDrawing {
    public func example(_ request: PresentationRequest) async -> WalkExample? { nil }

    public func drawResult(_ request: PresentationRequest) async -> WhiteboardDrawResult {
        await draw(request).map { .drawn(boardID: $0) } ?? .nothingDrawn
    }
}

public enum WhiteboardDrawResult: Sendable, Equatable {
    case drawn(boardID: UUID)
    /// The explain step's drawing has no process, so nothing is drawn on purpose; no fallback island follows.
    case skipped(reason: String)
    case nothingDrawn
}

public enum WalkExample: Sendable, Equatable {
    case json(String)
    /// The island is written as a plain answer.
    case notAProcess(reason: String)
}

public protocol SketchFocusing: Sendable {
    func focusSketch(boardID: UUID) async
    /// The view moves to the drawing that holds `parts` (empty: the last drawn) and fits it whole.
    func focusDrawing(boardID: UUID, around parts: [String]) async
}

extension SketchFocusing {
    public func focusDrawing(boardID: UUID, around parts: [String]) async { await focusSketch(boardID: boardID) }
}

@MainActor
public protocol VoiceTurnIslandOutcomes: AnyObject {
    func holdVisual(_ visual: PendingVisual, islandID: String)
    func releaseVisual(islandID: String)
}

/// A scope with no board is a "no"; the request goes to the author or the collaboration model.
@MainActor
public final class VoiceTurnPresentation {
    private let followUps: FollowUpDriver
    private let authoring: AuthoringCoordinator
    private let outcomes: any VoiceTurnIslandOutcomes
    private let boardContext: BoardContextProvider
    private let whiteboard: any WhiteboardDrawing
    private let sketchFocus: any SketchFocusing

    /// How long a Read opening island waits for the source's figures after the voice answered.
    static let figureWaitSeconds: TimeInterval = 1.5

    public init(followUps: FollowUpDriver, authoring: AuthoringCoordinator, outcomes: any VoiceTurnIslandOutcomes,
                 boardContext: BoardContextProvider, whiteboard: any WhiteboardDrawing,
                 sketchFocus: any SketchFocusing) {
        self.followUps = followUps
        self.authoring = authoring
        self.outcomes = outcomes
        self.boardContext = boardContext
        self.whiteboard = whiteboard
        self.sketchFocus = sketchFocus
    }

    /// Returns at once and builds in a task, because `DispatchSink` awaits it in the pipeline; its spoken line is not read.
    public func presentIsland(sessionID: String, scope: () -> ConversationScope, request: PresentationRequest,
                               turns: [ConversationMessage]) {
        IslandQueueClock.mark(request.operationID, step: "presenter", reason: "hop to the main actor")
        guard case let .board(boardID, _) = scope() else {
            Trace.line("voice turn island: session \(sessionID.prefix(8)) has no board")
            TurnLedger.mark(request.operationID, "island_author", .failed, reason: "no_board")
            request.visual?.fail("no board")
            return
        }
        // A chat replay waits for this island's job, which exists only once the task below starts.
        ChatReplayBoards.shared.workStarted(board: boardID)
        let ledger = request.operationID.map { TurnLedger.Scope(op: $0) }
        Task {
            await TurnLedger.$scope.withValue(ledger) {
                await self.presentVoiceTurnIsland(request, turns: turns, boardID: boardID)
            }
            ChatReplayBoards.shared.workEnded(board: boardID)
        }
    }

    public func presentWhiteboard(scope: @escaping @MainActor @Sendable () -> ConversationScope,
                                   request: PresentationRequest, turns: [ConversationMessage]) {
        let whiteboard = self.whiteboard
        let sketchFocus = self.sketchFocus
        let replayBoard = scope().boardID
        ChatReplayBoards.shared.workStarted(board: replayBoard)
        Task { @MainActor [weak self] in
            defer { ChatReplayBoards.shared.workEnded(board: replayBoard) }
            let began = Date()
            let result = await TurnLedger.$scope.withValue(request.operationID.map { TurnLedger.Scope(op: $0) }) {
                await whiteboard.drawResult(request)
            }
            switch result {
            case .drawn: TurnLedger.mark(request.operationID, "whiteboard", .done, fields: ["outcome": "drawn"])
            case let .skipped(reason):
                TurnLedger.mark(request.operationID, "whiteboard", .failed, reason: "skipped: \(reason)")
            case .nothingDrawn:
                TurnLedger.mark(request.operationID, "whiteboard", .failed, reason: "nothing_drawn_island_fallback")
            }
            var attributes: [String: ProductEventValue] = [
                "canvas.whiteboard.added_by_explain": .bool(request.drawingAddedByExplain),
            ]
            switch result {
            case .drawn: attributes["canvas.whiteboard.outcome"] = .string("drawn")
            case let .skipped(reason):
                attributes["canvas.whiteboard.outcome"] = .string("skipped")
                attributes["canvas.skip_reason"] = .string(String(reason.prefix(300)))
            case .nothingDrawn: attributes["canvas.whiteboard.outcome"] = .string("island_fallback")
            }
            TurnTracing.record(request.operationID, "turn.whiteboard", start: began, attributes: attributes)
            if case let .skipped(reason) = result {
                Trace.line("collaboration: drawing skipped (\(reason)); no fallback island")
                Self.traceWalkSkipped(request, reason: "drawing_skipped")
                request.visual?.fail("skipped: \(reason)")
                return
            }
            guard case let .drawn(boardID) = result else {
                // The collaboration model drew nothing: the answer goes on an island, so the board is never left empty.
                guard let self, case let .board(boardID, _) = scope() else {
                    request.visual?.fail("nothing drawn")
                    return
                }
                Trace.line("collaboration: nothing drawn; falling back to an island answer")
                Self.traceWalkSkipped(request, reason: "nothing_drawn_island_fallback")
                TurnLedger.mark(request.operationID, "island_author", .queued, fields: ["placement": "new",
                                                                                          "target": "whiteboard_fallback"])
                await TurnLedger.$scope.withValue(request.operationID.map { TurnLedger.Scope(op: $0) }) {
                    await self.presentVoiceTurnIsland(Self.islandFallback(for: request), turns: turns, boardID: boardID)
                }
                return
            }
            // The view moves to the drawing itself and fits it whole, when the turn's camera says so.
            if TurnRecord.movesView(request.operationID.flatMap(TurnRecords.record(for:)), to: nil) {
                await sketchFocus.focusDrawing(boardID: boardID, around: Self.drawingParts(request.drawing))
            }
            request.visual?.resolve(Address(surface: "whiteboard"))
        }
    }

    /// A walk the plan promised that will not play says why.
    static func traceWalkSkipped(_ request: PresentationRequest, reason: String) {
        guard let way = request.explanation else { return }
        Trace.line("walk skipped place=whiteboard way=\(way.main.rawValue) reason=\(reason)"
                   + " op=\(request.operationID?.uuidString.prefix(8) ?? "-")")
    }

    static func drawingParts(_ drawing: Decide.DrawingMode?) -> [String] {
        switch drawing {
        case let .edit(address)?, let .walk(address)?: return address.part.map { [$0] } ?? []
        case .new?, nil: return []
        }
    }

    public static func islandFallback(for request: PresentationRequest) -> PresentationRequest {
        var island = request
        island.placement = .newIsland
        return island
    }

    /// The author gets the voice's context (less the speaking rules) and whole reply, so island and spoken answer share material.
    private func presentVoiceTurnIsland(_ request: PresentationRequest, turns: [ConversationMessage],
                                        boardID: UUID) async {
        IslandQueueClock.mark(request.operationID, step: "task", reason: "presenter task start")
        if request.visual?.isWithdrawn == true {
            IslandQueueClock.mark(request.operationID, step: "author", reason: "withdrawn", end: true)
            TurnLedger.mark(request.operationID, "island_author", .cancelled, reason: "withdrawn")
            Trace.line("voice turn island: withdrawn before its job started")
            return
        }
        let reply = request.spokenReply.isEmpty ? request.spokenGist : request.spokenReply
        var onShown: (@MainActor (AuthoringCoordinator.Job) -> Void)?
        let visual = request.visual
        if let visual {
            onShown = { [weak self] (job: AuthoringCoordinator.Job) in
                // The island has content; the held nudge plays.
                self?.outcomes.releaseVisual(islandID: job.islandID)
                visual.resolve(Address(surface: job.islandID))
            }
        }
        let context = VoiceTurnContext(
            conversation: request.conversation.isEmpty ? turns : request.conversation,
            blocks: request.voiceContext,
            passages: request.passages)
        // An island walk gets the example call's example; the author may use or replace it.
        var example: String?
        var explanation = request.explanation
        var explainPiece = request.explainPiece
        // A figure read as a whole (Timeline, entity diagram, Chart) has no worked example.
        if let piece = request.explainPiece, piece.needsExample(onIsland: true), request.explanation != nil {
            switch await whiteboard.example(request) {
            case let .json(json):
                example = json
                Trace.line("voice turn island: explain way example given way=\(piece.rawValue)")
            case let .notAProcess(reason):
                // The best-ranked way that needs no example is drawn instead; a way that needs one is never taken without it.
                let fallback = request.explanation?.fallback
                let note = fallback.map { "\($0.way.rawValue) score=\(String(format: "%.2f", $0.u))"
                    + " cut=\(String(format: "%.2f", $0.cut))" } ?? "none"
                if let fallback, fallback.reachesCut, !fallback.way.needsExample(onIsland: true),
                   var moved = request.explanation {
                    moved.main = fallback.way
                    moved.fallback = nil
                    explanation = moved
                    explainPiece = fallback.way
                    Trace.line("voice turn island: way_fallback=\(piece.rawValue):\(note) not a process "
                               + "reason=\(reason.prefix(160))")
                } else {
                    explanation = nil
                    explainPiece = nil
                    Trace.line("voice turn island: explain way skipped, not a process way=\(piece.rawValue) "
                               + "way_fallback=none best=\(note) reason=\(reason.prefix(160))")
                }
            case nil:
                Trace.line("voice turn island: explain way example none way=\(piece.rawValue)")
            }
        }
        // A code-change island waits at most `planWaitSeconds` for the plan filled on paste; packs with `quick_fill` wait the same way.
        let store = PullRequestMaterialStore.shared
        let presenterStarted = Date()
        let codeChange = request.presentation?.skill.map { pick in
            guard pick.confidence >= PresentationSkill.confidenceFloor,
                  let skill = PresentationSkillRegistry.shared.skill(pick.value),
                  skill.presentation.prompt("quick_fill") != nil else { return false }
            return store.entry(board: boardID).flatMap { PresentationSkillRegistry.shared.skill(presenting: $0.pr) }
                .map { PresentationSkill.normalisedID($0.id) == PresentationSkill.normalisedID(skill.id) } ?? false
        } ?? false
        if codeChange, store.planFilling(board: boardID) {
            let waitStarted = Date()
            let plan = await store.waitForPlan(board: boardID, atMost: PullRequestMaterialStore.planWaitSeconds)
            let waited = Int(Date().timeIntervalSince(waitStarted) * 1000)
            let pr = store.entry(board: boardID)?.pr.shortName ?? "none"
            if plan != nil {
                Trace.line("presentation-skills: island waited for paste plan pr=\(pr) waited_ms=\(waited)")
            } else if store.planFilling(board: boardID) {
                Trace.line("presentation-skills: paste plan wait ran out pr=\(pr) waited_ms=\(waited)"
                           + " limit_s=\(Int(PullRequestMaterialStore.planWaitSeconds)) fallback=recipe without plan")
            } else {
                Trace.line("presentation-skills: paste plan failed pr=\(pr) waited_ms=\(waited)"
                           + " fallback=recipe without plan")
            }
        }
        // The overview written ahead is not waited for: the island goes on at once and its job attaches to the call still writing it.
        // A single-source pack opens on the source's figure, waiting at most `figureWaitSeconds`.
        if let pick = request.presentation?.skill, pick.confidence >= PresentationSkill.confidenceFloor,
           PresentationSkillRegistry.shared.skill(pick.value)?.subjects.contains(PresentationSkill.documentSubject) == true,
           DocumentSourceStore.shared.figuresPending(board: boardID) {
            let waitStarted = Date()
            let ready = await DocumentSourceStore.shared.waitForFigures(board: boardID, atMost: Self.figureWaitSeconds)
            Trace.line("source figures wait run=quick waited_ms=\(Int(Date().timeIntervalSince(waitStarted) * 1000))"
                       + " ready=\(ready ? "yes" : "no")" + (ready ? "" : " fallback=drawn"))
        }
        let record = request.operationID.flatMap(TurnRecords.record(for:))
        let authorScope = TurnLedger.scope?.named("island_author")
            ?? request.operationID.map { TurnLedger.Scope(op: $0, part: "island_author") }
        guard let job = TurnLedger.$scope.withValue(authorScope, operation: { followUps.presentVoiceTurn(
            boardID: boardID, question: request.question, reply: reply, context: context,
            anchor: request.anchorIslandID.map {
                IslandDocument.Anchor(islandID: $0, block: request.anchorBlockID)
            },
            topic: boardContext.topic(for: boardID),
            placement: request.placement,
            islandID: request.islandID,
            presentation: request.presentation,
            explanation: explanation,
            explainPiece: explainPiece,
            example: example,
            requestedAt: codeChange ? presenterStarted : nil,
            record: record,
            onShown: onShown) }) else {
            IslandQueueClock.mark(request.operationID, step: "author", reason: "no job started", end: true)
            TurnLedger.mark(request.operationID, "island_author", .failed, reason: "no_job_started")
            Trace.line("voice turn island: no job started")
            visual?.fail("no island job")
            return
        }
        if case let .amend(address)? = request.placement, job.islandID != address.surface {
            // The held nudge resolves to the new island's address, not the one the plan named.
            Trace.line("voice turn island: amend \(address.surface) fell back to new island \(job.islandID)")
        }
        IslandQueueClock.mark(request.operationID, step: "author",
                              reason: "island placed and authoring job started", end: true)
        TurnLedger.note(request.operationID, "island_author", event: "job_placed",
                        fields: ["island": job.islandID])
        if let visual, visual.state == .pending { outcomes.holdVisual(visual, islandID: job.islandID) }
        if request.explainPiece == .code { ExplainCodeIslands.latest[boardID] = job.islandID }
        let jobID = job.id
        visual?.onWithdraw = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.outcomes.releaseVisual(islandID: job.islandID)
                self.authoring.withdraw(jobID: jobID)
            }
        }
        // The landing line follows the turn's record.
        TurnLedger.bindRun(job.id, op: request.operationID, part: "island_author")
        // Hold the example with the island so a whiteboard redraw walks the same one; only on a new island, never replacing an amended island's record.
        var amendsThisIsland = false
        if case let .amend(address)? = request.placement, address.surface == job.islandID { amendsThisIsland = true }
        if example != nil, !amendsThisIsland, let task = ExampleWriterTasks.shared.existing(request.operationID),
           case let .record(record) = await task.value {
            ExchangeRecordStore.shared.setWalked(record, island: job.islandID)
            Trace.line("voice turn island: example record held island=\(job.islandID) steps=\(record.steps.count)")
        }
    }
}
