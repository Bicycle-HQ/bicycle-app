import Base
import Foundation
import Runtime
import Stage

/// Removing an island releases its hold; removing the last px0 island releases the px0 hold.
/// Closing or minimizing the window releases nothing.
@MainActor
public enum ServedPreviewLifetime {
    static let px0Token = "px0"
    static let px0TaskIDPrefix = "px0:"

    /// Wiring the same board again replaces the closure.
    public static func wire(_ coordinator: BoardCanvasCoordinator, supervisor: ServeSupervisor) {
        let boardID = coordinator.boardID
        coordinator.onPreviewRemoved = { [weak coordinator, weak supervisor] islandID, taskID in
            guard let supervisor else { return }
            supervisor.release(ServeHolder(boardID: boardID, token: islandID))
            guard taskID?.hasPrefix(px0TaskIDPrefix) == true,
                  coordinator?.hasPreview(taskIDPrefix: px0TaskIDPrefix) == false else { return }
            Trace.line("served preview: last px0 island removed on board=\(String(boardID.uuidString.prefix(8)))")
            supervisor.release(ServeHolder(boardID: boardID, token: px0Token))
        }
    }
}
