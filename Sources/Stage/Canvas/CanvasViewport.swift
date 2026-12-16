import Base
import Foundation

/// Pure pan/zoom math. Zooming around a screen point keeps the canvas point under it fixed: `screen
/// = (canvas - offset) * zoom`.
public struct CanvasViewport: Equatable, Sendable {
    /// Below 45% an island's name and "about" line cannot be read.
    public static let minZoom: Double = 0.45

    public static let maxZoom: Double = 4.0

    public var offset: BoardPoint

    /// Kept in `[minZoom, maxZoom]` by every method; direct field mutation is not guarded.
    public var zoom: Double

    public init(offset: BoardPoint = .zero, zoom: Double = 1.0) {
        self.offset = offset
        self.zoom = CanvasViewport.clamped(zoom)
    }

    private static func clamped(_ zoom: Double) -> Double {
        min(max(zoom, minZoom), maxZoom)
    }

    public func toScreen(_ canvasPoint: BoardPoint) -> BoardPoint {
        BoardPoint(
            x: (canvasPoint.x - offset.x) * zoom,
            y: (canvasPoint.y - offset.y) * zoom
        )
    }

    /// Exact inverse of `toScreen`.
    public func toCanvas(_ screenPoint: BoardPoint) -> BoardPoint {
        BoardPoint(
            x: screenPoint.x / zoom + offset.x,
            y: screenPoint.y / zoom + offset.y
        )
    }

    /// `newZoom` is clamped before solving the offset, so the anchor holds at the clamped zoom.
    public func zoomed(to newZoom: Double, around screenPoint: BoardPoint) -> CanvasViewport {
        let clampedZoom = CanvasViewport.clamped(newZoom)
        let anchorCanvasPoint = toCanvas(screenPoint)
        let newOffset = BoardPoint(
            x: anchorCanvasPoint.x - screenPoint.x / clampedZoom,
            y: anchorCanvasPoint.y - screenPoint.y / clampedZoom
        )
        return CanvasViewport(offset: newOffset, zoom: clampedZoom)
    }

    /// `screenDelta` is in screen units; `offset` moves by `screenDelta / zoom`.
    public func panned(by screenDelta: BoardSize) -> CanvasViewport {
        CanvasViewport(
            offset: BoardPoint(
                x: offset.x + screenDelta.width / zoom,
                y: offset.y + screenDelta.height / zoom
            ),
            zoom: zoom
        )
    }

    /// Doubles the spacing at lower zooms so dots stay roughly put on screen. Exclusive at 0.3 and
    /// 0.15.
    public static func dotSpacing(base: Double, forZoom zoom: Double) -> Double {
        if zoom < 0.15 { return base * 4 }
        if zoom < 0.3 { return base * 2 }
        return base
    }

    public func visibleRect(viewportSize: BoardSize) -> BoardRect {
        BoardRect(
            x: offset.x,
            y: offset.y,
            width: viewportSize.width / zoom,
            height: viewportSize.height / zoom
        )
    }
}
