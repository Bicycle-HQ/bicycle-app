import Foundation

/// Something on one board's canvas that the app reacts to.
public enum BoardEvent: Sendable, Equatable {
    /// The island-walk cursor moves to the block.
    case islandCueShown(Address)
    /// The previous reply's cues ended; a barge-in puts the cursor back to the last block heard in full.
    case cuesReset(CueReset)
    /// Once per batch the page sends.
    case personEdited([Decide.BoardEdit])
    /// Words during a drawing period are kept as context, no reply.
    case speechKeptAsContext(String)
    /// The answer covers the edits waiting.
    case answeredWhileDrawing
}

@MainActor
public protocol BoardEventObserver: AnyObject {
    func boardEvent(_ event: BoardEvent, board: UUID)
}

@MainActor
public protocol BoardEvents: AnyObject {
    /// Told synchronously on the main actor, in add order. Held weakly; adding twice does nothing.
    func addObserver(_ observer: any BoardEventObserver, board: UUID)
}
