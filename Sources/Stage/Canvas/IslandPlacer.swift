import Base
import Foundation

/// Islands are laid out flat, not ranked by edges. `occupied` is never moved, only routed around; only `prepend` moves row islands.
public enum IslandPlacer {
    public static let gap: Double = 60
    public static let origin = BoardPoint(x: 40, y: 40)

    /// Starts right of `parent` (or of everything), then steps down until clear; frames are inset 1
    /// pt so touching is not overlap.
    public static func place(size: BoardSize, parent: BoardRect?, occupied: [BoardRect], avoid: [BoardRect] = []) -> BoardRect {
        let blockers = occupied + avoid
        var candidate: BoardRect
        if let parent {
            candidate = BoardRect(x: parent.maxX + gap, y: parent.minY, width: size.width, height: size.height)
        } else if let rightmost = occupied.max(by: { $0.maxX < $1.maxX }) {
            candidate = BoardRect(x: rightmost.maxX + gap, y: origin.y, width: size.width, height: size.height)
        } else {
            candidate = BoardRect(origin: origin, size: size)
        }

        var guardCount = 0
        while blockers.contains(where: { candidate.intersects($0.insetBy(dx: 1, dy: 1)) }), guardCount < 200 {
            candidate.origin.y += size.height + gap
            guardCount += 1
        }

        // Stepping down may never clear a dense column; the no-parent spot past `rightmost.maxX` always does.
        if blockers.contains(where: { candidate.intersects($0.insetBy(dx: 1, dy: 1)) }),
           let rightmost = blockers.max(by: { $0.maxX < $1.maxX }) {
            candidate = BoardRect(x: rightmost.maxX + gap, y: origin.y, width: size.width, height: size.height)
        }

        return candidate
    }

    /// Nearest the view's centre; nil when nothing fits. At most 60 grid steps a side keeps it cheap at any zoom.
    public static func freeSpot(size: BoardSize, in view: BoardRect, occupied: [BoardRect],
                                margin: Double = 24, clearance: Double = 24) -> BoardRect? {
        let inner = view.insetBy(dx: margin, dy: margin)
        guard inner.width >= size.width, inner.height >= size.height else { return nil }
        let blockers = occupied.filter { $0.width > 0 && $0.height > 0 }
            .map { $0.insetBy(dx: -clearance, dy: -clearance) }
        let spanX = inner.width - size.width
        let spanY = inner.height - size.height
        let step = max(8, max(spanX, spanY) / 60)
        let centre = BoardPoint(x: view.midX, y: view.midY)
        var best: (frame: BoardRect, distance: Double)?
        var y: Double = 0
        while y <= spanY + 0.5 {
            var x: Double = 0
            while x <= spanX + 0.5 {
                let frame = BoardRect(x: inner.minX + min(x, spanX), y: inner.minY + min(y, spanY),
                                   width: size.width, height: size.height)
                let distance = hypot(frame.midX - centre.x, frame.midY - centre.y)
                if distance < (best?.distance ?? .infinity), !blockers.contains(where: { frame.intersects($0) }) {
                    best = (frame, distance)
                }
                x += step
            }
            y += step
        }
        // The exact centre is often free and off the grid.
        let centred = BoardRect(x: view.midX - size.width / 2, y: view.midY - size.height / 2,
                             width: size.width, height: size.height)
        if inner.contains(centred), !blockers.contains(where: { centred.intersects($0) }) { return centred }
        return best?.frame
    }

    /// The conversation row is newest first. Row frames shift right past any `fixed` frame; `fixed`
    /// frames never move.
    public static func prepend(size: BoardSize, row: [String: BoardRect], fixed: [BoardRect])
        -> (frame: BoardRect, moved: [String: BoardRect]) {
        var frame = BoardRect(origin: origin, size: size)
        while let blocker = fixed.first(where: { frame.intersects($0.insetBy(dx: 1, dy: 1)) }) {
            frame.origin.x = blocker.maxX + gap
        }
        let shift = size.width + gap
        var moved: [String: BoardRect] = [:]
        var placed: [BoardRect] = [frame]
        var minX = frame.maxX + gap
        let ordered = row.sorted { a, b in
            a.value.minX == b.value.minX ? a.key < b.key : a.value.minX < b.value.minX
        }
        for (id, original) in ordered {
            var candidate = original.offsetBy(dx: shift, dy: 0)
            candidate.origin.x = max(candidate.minX, minX)
            while let blocker = (fixed + placed).first(where: { candidate.intersects($0.insetBy(dx: 1, dy: 1)) }) {
                candidate.origin.x = blocker.maxX + gap
            }
            moved[id] = candidate
            placed.append(candidate)
            minX = candidate.maxX + gap
        }
        return (frame, moved)
    }
}
