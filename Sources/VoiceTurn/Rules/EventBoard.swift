import Base
import Foundation

/// The board whose whiteboard changed, else the selected board; `nil` for events whose plans read no board.
public enum EventBoard {
    public static func boardID(for event: Decide.Event, boards: [Board], selected: Board?,
                                sketchIslandID: (UUID) -> String?) -> UUID? {
        guard case let .change(address, _, _, _) = event else { return nil }
        return boards.first { sketchIslandID($0.id) == address.surface }?.id
            ?? selected?.id
    }
}
