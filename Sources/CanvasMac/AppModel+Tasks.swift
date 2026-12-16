import Foundation
import Base
import Decide
import Stage
import Work
import CanvasAssembly

// A run naming the notepad writes its result there; the whiteboard sends one note per drawing period to each linked task.

extension AppModel {

    func wireTaskOutputs() {
        let manager = manager
        let registry = canvasRegistry
        reportDelivery.resultsToNotepad = { [weak manager] workTaskID in
            manager?.lookups.tasks.first(where: { $0.id == workTaskID })?.resultsToNotepad ?? false
        }
        manager.onNotepadOutput = { [weak manager] boardID, boardTaskID in
            guard let canvas = registry.coordinator(for: boardID) else { return }
            let id: SurfaceID
            if let existing = canvas.notepadID {
                id = existing
                _ = canvas.setMinimized(islandID: id, false)
            } else {
                id = canvas.mintEditable(kind: Notepad.draftKind, title: Notepad.title, cause: "agent output")
                // Not for dictation: writing focus would send the person's next words into it.
                if canvas.writingFocus == id { canvas.setWritingFocus(nil) }
            }
            // The store's next change moves a just-made notepad into the task's area (`adoptRecentIslands`).
            if let boardTaskID { manager?.boardTasks.addIsland(id, to: boardTaskID, boardID: boardID) }
            _ = canvas.showRequested(Address(surface: id))
            Trace.line("task notepad opened notepad=\(id) task=\(boardTaskID.map(BoardTaskStore.traceID) ?? "none")")
        }
        // Once work for a task goes out, its unsent, unedited drafts leave the board.
        manager.onRunLinkedToBoardTask = { [weak self] boardID, taskID in
            guard let self, let canvas = registry.coordinator(for: boardID) else { return }
            canvas.removeUnusedDrafts(of: taskID, keeping: self.sendingBriefs)
        }
        // Sent images leave the paste tray; the files stay on disk and in the brief.
        manager.onPersonRunStarted = { [weak self] boardID, brief in
            let sent = registry.pastedItems(for: boardID).filter { $0.kind == .image && brief.contains($0.text) }
            guard !sent.isEmpty else { return }
            for item in sent { self?.removePaste(item, boardID: boardID) }
            Trace.line("paste images cleared sent=\(sent.count) board=\(String(boardID.uuidString.prefix(8)))")
        }
        boardEvents.onDrawingPeriodEnded = { [weak manager] boardID, response in
            guard let manager else { return }
            let sketch = registry.coordinator(for: boardID)?.sketchIslandID
            let edits = response.edits.filter { sketch == nil || $0.address.surface == sketch }
            guard let note = BoardTask.drawingNote(edits.map(\.words)) else { return }
            for task in manager.boardTasks.whiteboardTasks(boardID: boardID) {
                let running = manager.lookups.tasks.last { work in
                    work.boardTaskID == task.id && work.isOpen
                        && manager.lookups.runs.contains { $0.taskID == work.id && !$0.state.isTerminal }
                }
                if let running {
                    let outcome = manager.lookups.send(.refine(note, by: WorkTask.person), to: running.id)
                    Trace.line("task whiteboard note task=\(BoardTaskStore.traceID(task.id)) edits=\(edits.count) "
                               + "delivered=agent outcome=\(outcome)")
                } else {
                    manager.boardTasks.addNote(note, to: task.id, boardID: boardID)
                    Trace.line("task whiteboard note task=\(BoardTaskStore.traceID(task.id)) edits=\(edits.count) "
                               + "delivered=instructions")
                }
            }
        }
    }
}
