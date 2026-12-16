import Base
import Decide
import Stage
import Work
import VoiceTurn
import CanvasAssembly
import Foundation

/// Plans each event through `EventPlanRunner` (CanvasCore); this adapter only routes each notice piece.
final class AppEventSink: EventSink, @unchecked Sendable {
    typealias DecisionHandler = @MainActor (_ question: String, _ options: [String], _ task: UUID?) async -> Void

    struct TaskContext {
        var brief: String
        var scope: ConversationScope
        /// The person's task and the run that reported.
        var boardTaskID: UUID? = nil
        var runID: UUID? = nil
    }

    private let outlet: Outlet
    private let runner: EventPlanRunner

    typealias BoardFor = @MainActor (Decide.Event) -> (any BoardStateProvider)?

    @MainActor
    init(voice: VoiceModel, ledger: ActivityLedger, sessionID: @escaping @MainActor () -> String?,
         task: @escaping @MainActor (UUID) -> TaskContext?, board: @escaping BoardFor = { _ in nil }) {
        outlet = Outlet(voice: voice, ledger: ledger, sessionID: sessionID, task: task)
        runner = EventPlanRunner(outlet: outlet, board: { event in
            guard let provider = await board(event) else { return .empty }
            return await provider.boardState()
        })
    }

    @MainActor var onDecision: DecisionHandler {
        get { outlet.onDecision }
        set { outlet.onDecision = newValue }
    }

    typealias StageHandler = @MainActor (_ plan: Decide.TurnPlan, _ event: Decide.Event) async -> Void

    @MainActor var onStage: StageHandler {
        get { outlet.onStage }
        set { outlet.onStage = newValue }
    }

    func receive(_ event: Decide.Event) {
        runner.receive(event)
    }

    var holdAlerts: (@Sendable () -> Bool)? {
        get { runner.holdAlerts }
        set { runner.holdAlerts = newValue }
    }

    func releaseHeld() {
        runner.releaseHeld()
    }

    static func historyLine(_ text: String, event: Decide.Event, brief: String?) -> String? {
        guard case let .report(report, _) = event else { return nil }
        if report.outcome == .failed, let brief { return "[Task failed] \(brief) — \(text)" }
        return "[Canvas] " + text
    }

    @MainActor
    private final class Outlet: NoticeOutlet {
        weak var voice: VoiceModel?
        weak var ledger: ActivityLedger?
        let sessionID: @MainActor () -> String?
        let task: @MainActor (UUID) -> TaskContext?
        var onDecision: DecisionHandler = { _, _, _ in }
        var onStage: StageHandler = { _, _ in }

        init(voice: VoiceModel, ledger: ActivityLedger, sessionID: @escaping @MainActor () -> String?,
             task: @escaping @MainActor (UUID) -> TaskContext?) {
            self.voice = voice
            self.ledger = ledger
            self.sessionID = sessionID
            self.task = task
        }

        private func context(_ event: Decide.Event) -> TaskContext? {
            event.task.flatMap { task($0) }
        }

        /// Shown and recorded either way; only the voice is the person's choice.
        private func speaks(_ event: Decide.Event) -> Bool {
            let kind: NotificationPolicy.Event
            switch event.noticeKind {
            case .consent: kind = .needsYou
            case .agentFinished: kind = .result
            case .agentFailed: kind = .failed
            case .edit, .alert: kind = .progress
            }
            return voice?.delivery(for: kind, boardID: context(event)?.scope.boardID).speak ?? false
        }

        func speak(_ text: String, urgency: Urgency, event: Decide.Event) async {
            guard speaks(event) else { return }
            // A finished task run is held for a gap and offered again once if cut.
            if case .report = event, let context = context(event), let taskID = context.boardTaskID {
                voice?.speakTaskResult(text, taskID: taskID, runID: context.runID, boardID: context.scope.boardID,
                                      scope: context.scope)
                return
            }
            // Filed under the consent id, so an answer on the island or the bell cuts it.
            await voice?.speakNotice(text, urgency: urgency, scope: context(event)?.scope, owner: event.speechOwner)
        }

        func record(_ text: String, urgency: Urgency, event: Decide.Event) async {
            let context = context(event)
            ledger?.recordNotice(sessionID: context?.scope.sessionID ?? sessionID() ?? "", text: text,
                                 urgency: urgency, task: event.task)
            if let line = AppEventSink.historyLine(text, event: event, brief: context?.brief) {
                await voice?.noteNotice(line, scope: context?.scope)
            }
        }

        func decide(question: String, options: [String], task: UUID?) async {
            await onDecision(question, options, task)
        }

        func respond(_ frame: EventVoiceFrame, urgency: Urgency, event: Decide.Event) async -> Bool {
            guard speaks(event) else { return false }
            return await voice?.respondToEvent(frame, urgency: urgency) ?? false
        }

        func stage(_ plan: Decide.TurnPlan, event: Decide.Event) async {
            await onStage(plan, event)
        }
    }
}

extension AppEventSink {
    @MainActor
    static func make(voice: VoiceModel, manager: SessionManager, registry: CanvasCoordinatorRegistry,
                     staging: BoardStagingFactory) -> AppEventSink {
        let sink = AppEventSink(
            voice: voice, ledger: manager.activityLedger,
            sessionID: { [weak manager] in manager?.selectedSessionID },
            task: { [weak manager] id in
                guard let run = manager?.lookups.runs.last(where: { $0.taskID == id }) else { return nil }
                let boardTaskID = manager?.lookups.tasks.first { $0.id == id }?.boardTaskID
                return AppEventSink.TaskContext(brief: run.brief, scope: run.scope, boardTaskID: boardTaskID,
                                                runID: run.id)
            },
            board: { [weak manager, weak staging] event in
                guard let manager, let staging,
                      let boardID = EventBoard.boardID(for: event, boards: manager.boards,
                                                       selected: manager.selectedBoard,
                                                       sketchIslandID: { registry.coordinator(for: $0)?.sketchIslandID })
                else { return nil }
                return staging.boardStateProvider(for: boardID)
            })
        // "on the board" when the task or run placed an island there, else "in Activity".
        voice.runPlacedIsland = { [weak manager] taskID, runID, boardID in
            guard let manager, let boardID else { return false }
            if let taskID, let task = manager.boardTasks.task(taskID, boardID: boardID) {
                return !task.islandIDs.isEmpty
            }
            if let runID, let task = manager.boardTasks.task(forRun: runID, boardID: boardID) {
                return !task.islandIDs.isEmpty
            }
            return false
        }
        // Alerts wait while the person points with the laser.
        sink.holdAlerts = { registry.laserHoldsEvents }
        registry.onLaserReleased = { [weak sink] in sink?.releaseHeld() }
        // With Talk off no voice model stages the plan, so the highlight is shown here.
        sink.onStage = { [weak manager, weak staging] plan, event in
            guard let manager, let staging else { return }
            let boardID = EventBoard.boardID(for: event, boards: manager.boards, selected: manager.selectedBoard,
                                             sketchIslandID: { registry.coordinator(for: $0)?.sketchIslandID })
            let ran = await staging.planStaging(for: boardID).stage(plan)
            Trace.line("event staged with no voice model, \(ran.count) action(s) ran")
        }
        return sink
    }
}
