import Base
import Foundation
import Runtime
import Stage
import Whiteboard

extension CanvasDrawer {
    /// Uses the spoken path's shorter idle window (`graphIdleTimeout`).
    public init(
        registry: CanvasCoordinatorRegistry,
        boardID: UUID?,
        repoPath: String = FileManager.default.currentDirectoryPath,
        layout: any LayoutEngine = LayeredLayout(),
        journalAuthor: String? = nil
    ) {
        self.init(registry: registry, boardID: boardID, repoPath: repoPath, layout: layout,
                  graph: EntireCodeGraph(options: .init(idleTimeout: CanvasDrawer.graphIdleTimeout)),
                  journalAuthor: journalAuthor)
    }
}
