import Foundation
import Base

public struct LaserBoard: Sendable {
    public var islands: [CanvasObject]
    /// The board draws only islands, so every other object is lifted sketch content, framed in the sketch's scene space.
    public var sketchObjects: [CanvasObject]
    public var sketchIslandID: String
    /// nil when unknown or left out of its last report (it may have moved).
    public var sketchCamera: IslandScene.AppState?
    /// Screen points.
    public var titleBarPoints: [String: Double]
    public var boardZoom: Double
    public var presented: Bool
    public var liveIslands: Set<String>

    public init(islands: [CanvasObject], sketchObjects: [CanvasObject], sketchIslandID: String,
                sketchCamera: IslandScene.AppState?, titleBarPoints: [String: Double], boardZoom: Double,
                presented: Bool, liveIslands: Set<String>) {
        self.islands = islands
        self.sketchObjects = sketchObjects
        self.sketchIslandID = sketchIslandID
        self.sketchCamera = sketchCamera
        self.titleBarPoints = titleBarPoints
        self.boardZoom = boardZoom
        self.presented = presented
        self.liveIslands = liveIslands
    }
}

/// Fails open: anything it cannot place for sure is a blocker, so a stroke over it sends the screenshot.
public enum LaserCandidates {
    static let webTypes: Set<String> = [NativeIslandCatalog.webview.type, NativeIslandCatalog.preview.type,
                                        NativeIslandCatalog.image.type]

    public static func resolve(strokes: [LaserStroke], board: LaserBoard) -> LaserResolution {
        let (candidates, blockers) = build(board)
        return LaserTargets.resolve(strokes: strokes, candidates: candidates, blockers: blockers)
    }

    public static func resolve(stroke: LaserStroke, board: LaserBoard) -> LaserStrokeResult {
        let (candidates, blockers) = build(board)
        return LaserTargets.resolveStroke(stroke, candidates: candidates, blockers: blockers)
    }

    public static func build(_ board: LaserBoard) -> (candidates: [LaserCandidate], blockers: [LaserBlocker]) {
        var candidates: [LaserCandidate] = []
        var blockers: [LaserBlocker] = []
        if board.presented {
            blockers.append(LaserBlocker(frame: .infinite, reason: "presented"))
        }
        let islands = board.islands.filter { $0.kind == .island && !$0.hidden }
        for island in islands {
            let name = island.label ?? "Island"
            let finite = [island.frame.origin.x, island.frame.origin.y, island.frame.size.width,
                          island.frame.size.height].allSatisfy(\.isFinite)
            guard finite else { continue }
            let minimized = island.island?.minimized ?? false
            if !minimized {
                candidates.append(LaserCandidate(id: island.id, label: name, frame: island.frame, circleOnly: true))
            }
            let type = island.island?.islandType ?? NativeIslandCatalog.excalidraw.type
            if island.id == board.sketchIslandID {
                if let reason = sketchUnreadable(island, board: board) {
                    blockers.append(LaserBlocker(frame: island.frame, reason: reason, islandID: island.id))
                }
            } else if minimized {
                blockers.append(LaserBlocker(frame: island.frame, reason: "island_not_live", islandID: island.id))
            } else {
                blockers.append(LaserBlocker(frame: island.frame,
                                             reason: webTypes.contains(type) ? "web_island" : "island_content",
                                             islandID: island.id))
            }
        }
        // Which overlapping island is on top is not modelled here.
        for (index, first) in islands.enumerated() {
            for second in islands.dropFirst(index + 1) {
                let overlap = first.frame.intersection(second.frame)
                if !overlap.isNull, overlap.width > 0, overlap.height > 0 {
                    // First, so an overlap is named as the reason.
                    blockers.insert(LaserBlocker(frame: overlap, reason: "overlap"), at: 0)
                }
            }
        }
        if let sketch = islands.first(where: { $0.id == board.sketchIslandID }),
           sketchUnreadable(sketch, board: board) == nil,
           let camera = board.sketchCamera, let titleBar = board.titleBarPoints[sketch.id] {
            let name = sketch.label ?? "Sketch"
            for object in board.sketchObjects where !object.hidden && object.kind != .island {
                // An arrow's Excalidraw box does not follow its points, so edges are left out.
                guard object.kind != .edge,
                      let frame = LaserTargets.islandBoardRect(
                          scene: object.frame, islandFrame: sketch.frame, titleBarPoints: titleBar,
                          islandZoom: camera.zoom, scrollX: camera.scrollX, scrollY: camera.scrollY,
                          boardZoom: board.boardZoom)
                else { continue }
                candidates.append(LaserCandidate(id: object.id, label: object.label ?? object.id, frame: frame,
                                                 islandID: sketch.id, islandName: name))
            }
        }
        return (candidates, blockers)
    }

    static func sketchUnreadable(_ sketch: CanvasObject, board: LaserBoard) -> String? {
        if sketch.island?.minimized == true { return "island_not_live" }
        if sketch.frame.width <= 0 || sketch.frame.height <= 0 { return "island_unmapped" }
        guard board.liveIslands.contains(sketch.id) else { return "island_not_live" }
        guard let camera = board.sketchCamera, camera.isUsable,
              let titleBar = board.titleBarPoints[sketch.id], titleBar.isFinite, titleBar >= 0,
              board.boardZoom.isFinite, board.boardZoom > 0
        else { return "island_unmapped" }
        return nil
    }
}
