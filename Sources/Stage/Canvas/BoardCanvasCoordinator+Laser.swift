import Foundation
import Base

extension BoardCanvasCoordinator {
    /// Screen points; 0 while its title is lifted above the frame.
    public func noteIslandTitleBarHeight(_ islandID: String, points: Double) {
        islandTitleBarHeights[islandID] = points
    }

    var laserBoard: LaserBoard {
        let zoom = canvas.viewport.zoom
        let sketchID = sketchIslandID
        let camera = sketchCameraReported ? document[sketchID]?.island?.scene?.appState : nil
        let islands = canvas.displayedIslands.filter { $0.kind == .island }
        let live = Set(islands.map(\.id).filter { id in
            IslandHostModel.detailLevel(zoom: zoom, focused: canvas.keepsLive(id), hasSnapshot: false) == .live
        })
        return LaserBoard(
            islands: islands,
            sketchObjects: document.objects.values.filter { $0.kind != .island }.sorted { $0.id < $1.id },
            sketchIslandID: sketchID, sketchCamera: camera, titleBarPoints: islandTitleBarHeights,
            boardZoom: zoom, presented: canvas.presentedIslandID != nil, liveIslands: live)
    }

    /// Resolved at the stroke's end.
    func resolveLaser(_ stroke: LaserStroke) -> LaserStrokeResult {
        let board = laserBoard
        #if DEBUG
        if ProcessInfo.processInfo.environment["CANVAS_LASER_DEBUG"] != nil {
            for candidate in LaserCandidates.build(board).candidates where candidate.islandID != nil {
                let f = candidate.frame
                Trace.line("laser candidate id=\(candidate.id) board=(\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height)))")
            }
        }
        #endif
        return LaserCandidates.resolve(stroke: stroke, board: board)
    }
}
