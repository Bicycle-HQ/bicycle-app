import Foundation

// `AppPlanStaging` runs it after each exchange while the board has a notepad; `NotepadKeeper` implements it with one small call.

public protocol NotepadKeeping: Sendable {
    /// Bullet lines without "- ". Never throws: a failed or slow call adds nothing.
    func additions(notepad: String, exchange: [ConversationMessage]) async -> [String]
}
