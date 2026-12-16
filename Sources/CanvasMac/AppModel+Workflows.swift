import Base
import Foundation
import Work

extension AppModel {
    func observeWorkflows(on boardID: UUID) {
        guard let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        defer { workflowBoardRegistered(boardID) }
        coordinator.onWorkflowCompiled = { [weak self] draft, typed in
            self?.workflowCompiled(draft, typed: typed, boardID: boardID) ?? Decide.Line.workflowNotCompiled
        }
        coordinator.onWorkflowLine = { [weak self] line, typed in
            guard let self else { return }
            let session = manager.boards.first(where: { $0.id == boardID }).flatMap { manager.session(for: $0) }
            speakAside(for: session, lane: typed ? .typed : .spoken, as: .announcement(.waitForPause), line)
        }
        coordinator.onWorkflowTurn = { [weak self] turn in
            self?.workflowTurn(turn, boardID: boardID)
        }
        coordinator.workflowFacts = { [weak self] in
            guard let self else { return (false, nil, false) }
            let here = workflowRunner.boardID == boardID
            let question = here ? workflowRunner.question?.question : nil
            return (pendingWorkflow?.boardID == boardID, question, here && workflowRunner.isRunning)
        }
        coordinator.savedWorkflowNames = { [weak self] in self?.savedWorkflowNames ?? [] }
        refreshSavedWorkflowNames()
    }

    var isShowingPendingWorkflow: Bool {
        get { pendingWorkflow != nil }
        set { if !newValue { cancelPendingWorkflow() } }
    }

    func workflowCompiled(_ draft: WorkflowDraft, typed: Bool, boardID: UUID) -> String {
        guard let plan = draft.plan else {
            AppModel.trace("workflow not compiled: \(draft.problems.first ?? "no plan")")
            return Decide.Line.workflowNotCompiled
        }
        guard let board = manager.boards.first(where: { $0.id == boardID }),
              let session = manager.session(for: board) else {
            AppModel.trace("workflow compiled for a board with no session board=\(boardID)")
            return Decide.Line.workflowNotCompiled
        }
        removePendingWorkflowMarks()
        pendingWorkflow = PendingWorkflow(plan: plan, problems: draft.problems, source: draft, session: session,
                                          boardID: boardID, lane: typed ? .typed : .spoken)
        drawPendingWorkflow()
        AppModel.trace("workflow pending name=\(plan.name) steps=\(plan.steps.count) problems=\(draft.problems.count)")
        return draft.problems.first.map(Decide.Line.workflowBlocked) ?? Decide.Line.workflowReady(typed: typed)
    }

    func workflowTurn(_ turn: Decide.WorkflowTurn, boardID: UUID) -> String? {
        switch turn {
        case .compile:
            return nil
        case let .run(typed):
            guard pendingWorkflow?.boardID == boardID else { return nil }
            if typed { pendingWorkflow?.lane = .typed }
            let problems = runPendingWorkflow()
            return problems.first.map(Decide.Line.workflowCantRunYet) ?? Decide.Line.workflowStarted
        case .cancel:
            if workflowRunner.boardID == boardID, workflowRunner.isRunning {
                workflowRunner.stopWorkflow()
                return Decide.Line.workflowStopped
            }
            guard pendingWorkflow?.boardID == boardID else { return nil }
            cancelPendingWorkflow()
            return Decide.Line.workflowCancelled
        case let .answer(text):
            guard workflowRunner.boardID == boardID, let question = workflowRunner.question else { return nil }
            let verdict = question.decides ? WorkflowVerdict.fromSpokenAnswer(text) : nil
            AppModel.trace("workflow question answered by turn step=\(question.stepID)"
                           + " verdict=\(verdict?.rawValue ?? "none")")
            workflowRunner.answer(text, verdict: verdict)
            return Decide.Line.workflowAnswered
        case let .runSaved(name, rest, typed):
            return showSavedWorkflow(name, rest: rest, typed: typed, boardID: boardID)
        case .listSaved:
            refreshSavedWorkflowNames()
            AppModel.trace("workflow saved list count=\(savedWorkflowNames.count)")
            return Decide.Line.savedWorkflows(savedWorkflowNames)
        }
    }

    @discardableResult
    func runPendingWorkflow() -> [String] {
        guard let pending = pendingWorkflow else { return [] }
        let problems = workflowRunner.start(plan: pending.plan.withInput(pending.input), session: pending.session,
                                            lane: pending.lane)
        if problems.isEmpty {
            pendingWorkflow = nil
            pendingWorkflowStarted(boardID: pending.boardID)
        } else {
            // Plan problems keep Run off; a runner refusal is shown apart and leaves Run on.
            let planProblems = pending.plan.validate()
            pendingWorkflow?.problems = planProblems
            pendingWorkflow?.refusals = problems.filter { !planProblems.contains($0) }
        }
        AppModel.trace("workflow run from sheet started=\(problems.isEmpty)")
        return problems
    }

    func cancelPendingWorkflow() {
        guard pendingWorkflow != nil else { return }
        pendingWorkflow = nil
        removePendingWorkflowMarks()
        AppModel.trace("workflow sheet cancelled")
    }

    func updatePendingPlan(_ plan: WorkflowPlan) {
        guard var pending = pendingWorkflow, pending.plan != plan else { return }
        pending.plan = plan
        pending.problems = plan.validate()
        pending.refusals = []
        pendingWorkflow = pending
        relabelPendingWorkflow()
        AppModel.trace("workflow plan edited problems=\(pending.problems.count)")
    }
}
