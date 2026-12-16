import Foundation
import Base
import VoiceTurn

// While the notepad is open for writing, speech is notepad content unless the person names another target.

extension Decide.TurnRules {

    /// On screen with writing focus: focus already means "the person's words go here" and is ended by Esc, a tap elsewhere, another document, or a show of another island.
    var openNotepad: Decide.BoardState.EditableSurface? {
        guard let focus = board.writingFocus else { return nil }
        return board.editables.first { $0.surface == focus && Notepad.isNotepad(kindID: $0.kindID, title: $0.title) }
    }

    /// Dictated words land after what the notepad holds, as list items.
    func dictated(into notepad: Decide.BoardState.EditableSurface) -> Decide.TurnPlan? {
        guard let last = notepad.blocks.last else { return nil }
        var dictated = editPlan(Address(surface: notepad.surface, part: last.key), mode: .dictate, words: heardWords)
        dictated.blockShape = .list
        dictated.briefDecision = "notepad writing: dictated into \(notepad.surface)"
        return dictated
    }

    /// New work whose words name the notepad as input or output: its brief reads the notepad.
    var wordsUseNotepad: Bool {
        (board.notepad != nil && Notepad.refersTo(turn.text)) || Notepad.namesAsDestination(turn.text)
            || board.mergedRequest.map(Notepad.namesAsDestination) == true
    }

    /// When the words name the notepad as the result's destination, the agent's result is written
    /// into it.
    var wordsNameNotepadAsOutput: Bool {
        Notepad.namesAsDestination(turn.text) || board.mergedRequest.map(Notepad.namesAsDestination) == true
    }

    /// nil when the board has no notepad.
    func sendNotepadPlan(writing: Bool) -> Decide.TurnPlan? {
        let hasNotepad = board.editables.contains { Notepad.isNotepad(kindID: $0.kindID, title: $0.title) }
        guard let notepad = board.notepad else {
            return writing || hasNotepad ? said(Decide.Line.notepadEmpty) : nil
        }
        var ref = Decide.TaskRef(task: nil, action: .new, brief: Notepad.brief(words: heardWords, notepad: notepad),
                          detailedBrief: 0, taskSpecified: 1)
        ref.usesNotepad = true
        var sent = plan(.work(ref), pieces: [], budget: .none, actions: [.dispatch(ref)])
        sent.briefDecision = "notepad sent to a new agent writing=\(writing)"
        return sent
    }
}
