import Base
import Foundation
import JournalKit
import Stage
import Work

// Saved workflows are global, stored once in the journal; nothing runs until Run.

extension AppModel {

    func refreshSavedWorkflowNames() {
        guard let journal else { return }
        do {
            savedWorkflowNames = try journal.savedWorkflows().map(\.name)
        } catch {
            AppModel.trace("workflow saved list failed: \(error)")
        }
    }

    /// Replaces a same-named workflow; the sheet asks first. Nothing runs.
    func savePendingWorkflow(as name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pending = pendingWorkflow, !name.isEmpty, let journal else { return false }
        do {
            try journal.saveWorkflow(pending.plan, name: name)
        } catch {
            AppModel.trace("workflow save failed name=\(name): \(error)")
            return false
        }
        pendingWorkflow?.plan.name = name
        refreshSavedWorkflowNames()
        AppModel.trace("workflow saved name=\(name) steps=\(pending.plan.steps.count)")
        return true
    }

    /// Returns the line to say.
    func showSavedWorkflow(_ name: String, rest: String, typed: Bool, boardID: UUID) -> String {
        guard let saved = loadSavedWorkflow(name) else { return Decide.Line.savedWorkflowMissing(name) }
        guard let board = manager.boards.first(where: { $0.id == boardID }),
              let session = manager.session(for: board) else {
            AppModel.trace("workflow saved for a board with no session board=\(boardID)")
            return Decide.Line.savedWorkflowMissing(name)
        }
        let coordinator = canvasRegistry.coordinator(for: boardID)
        let selected = coordinator?.selectedTextForTurn ?? coordinator?.editableHighlight?.text
        let input = Self.savedWorkflowInput(rest: rest, selected: selected)
        let problems = saved.plan.validate()
        removePendingWorkflowMarks()
        pendingWorkflow = PendingWorkflow(
            plan: saved.plan, problems: problems,
            source: WorkflowDraft(words: saved.name, drawing: nil, plan: saved.plan, problems: problems),
            session: session, boardID: boardID, lane: typed ? .typed : .spoken, input: input)
        drawPendingWorkflow()
        AppModel.trace("workflow saved shown name=\(saved.name) steps=\(saved.plan.steps.count)"
                       + " input=\(input?.count ?? 0) problems=\(problems.count)")
        return problems.first.map(Decide.Line.workflowBlocked) ?? Decide.Line.savedWorkflowReady(saved.name, typed: typed)
    }

    func loadSavedWorkflowIntoSheet(_ name: String) {
        guard let pending = pendingWorkflow, let saved = loadSavedWorkflow(name) else { return }
        let problems = saved.plan.validate()
        removePendingWorkflowMarks()
        pendingWorkflow = PendingWorkflow(
            plan: saved.plan, problems: problems,
            source: WorkflowDraft(words: saved.name, drawing: nil, plan: saved.plan, problems: problems),
            session: pending.session, boardID: pending.boardID, lane: pending.lane, input: pending.input)
        drawPendingWorkflow()
        AppModel.trace("workflow saved loaded into sheet name=\(saved.name)")
    }

    func deleteSavedWorkflow(_ name: String) {
        guard let journal else { return }
        do {
            let deleted = try journal.deleteSavedWorkflow(named: name)
            AppModel.trace("workflow saved deleted name=\(name) found=\(deleted)")
        } catch {
            AppModel.trace("workflow delete failed name=\(name): \(error)")
        }
        refreshSavedWorkflowNames()
    }

    private func loadSavedWorkflow(_ name: String) -> SavedWorkflow? {
        do {
            if let saved = try journal?.savedWorkflow(named: name) { return saved }
            AppModel.trace("workflow saved not found name=\(name)")
        } catch {
            AppModel.trace("workflow saved read failed name=\(name): \(error)")
        }
        refreshSavedWorkflowNames()
        return nil
    }

    /// Nil when there is neither.
    static func savedWorkflowInput(rest: String, selected: String?) -> String? {
        let rest = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = selected?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (rest.isEmpty, selected.isEmpty) {
        case (true, true): return nil
        case (false, true): return "Input for this run: \(rest)"
        case (true, false): return "Input for this run, the text the person selected:\n\(selected)"
        case (false, false):
            return "Input for this run (the person said \"\(rest)\"), the text the person selected:\n\(selected)"
        }
    }
}
