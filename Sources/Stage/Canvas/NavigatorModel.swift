import Foundation
import Base

/// The navigator's projection of a board: every island as a rect and the camera as an outline.
/// Scaling preserves aspect so distances do not lie.
public struct NavigatorModel: Sendable {

    public struct Entry: Equatable, Sendable {
        public let id: String
        public let label: String
        public let rect: BoardRect
    }

    /// The map draws each task's area.
    public struct AreaEntry: Equatable, Sendable {
        public let area: TaskArea
        /// In minimap points.
        public let rect: BoardRect
    }

    public let areaRects: [AreaEntry]

    public let bounds: BoardRect?

    public let islandRects: [Entry]

    /// Minimap points, not clipped: a camera panned past the content runs off the edge. The view clips.
    public let viewportRect: BoardRect

    /// Top-to-bottom, then left-to-right within a row: Tab order and the island list order.
    public let readingOrder: [String]

    /// Kept so `canvasPoint(forMinimapPoint:)` inverts exactly the transform the rects used.
    private let scale: Double
    private let origin: BoardPoint

    private let fallbackCanvasPoint: BoardPoint

    public init(
        islands: [CanvasObject],
        viewport: CanvasViewport,
        viewportSize: BoardSize,
        minimapSize: BoardSize,
        areas: [TaskArea] = []
    ) {
        let objects = islands.filter { $0.kind == .island }
        let visible = viewport.visibleRect(viewportSize: viewportSize)
        fallbackCanvasPoint = BoardPoint(x: visible.midX, y: visible.midY)

        readingOrder = Self.readingOrder(of: objects)

        var union: BoardRect?
        for object in objects {
            union = union.map { $0.union(object.frame) } ?? object.frame
        }
        for area in areas {
            union = union.map { $0.union(area.rect) } ?? area.rect
        }
        let pad = BaseCanvasModel.fitPadding
        bounds = union.map { $0.insetBy(dx: -pad, dy: -pad) }

        guard let bounds = self.bounds, bounds.width > 0, bounds.height > 0,
              minimapSize.width > 0, minimapSize.height > 0
        else {
            islandRects = []
            areaRects = []
            viewportRect = .zero
            scale = 0
            origin = .zero
            return
        }

        let scale = min(minimapSize.width / bounds.width, minimapSize.height / bounds.height)
        let origin = BoardPoint(
            x: (minimapSize.width - bounds.width * scale) / 2,
            y: (minimapSize.height - bounds.height * scale) / 2
        )
        self.scale = scale
        self.origin = origin

        func project(_ rect: BoardRect) -> BoardRect {
            BoardRect(
                x: origin.x + (rect.minX - bounds.minX) * scale,
                y: origin.y + (rect.minY - bounds.minY) * scale,
                width: rect.width * scale,
                height: rect.height * scale
            )
        }

        let byID = Dictionary(objects.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        islandRects = readingOrder.compactMap { id in
            guard let object = byID[id] else { return nil }
            return Entry(id: id, label: object.label ?? "Island", rect: project(object.frame))
        }
        areaRects = areas.sorted { $0.slot < $1.slot }.map { AreaEntry(area: $0, rect: project($0.rect)) }
        viewportRect = project(visible)
    }

    /// With nothing projected, answers the centre of the current view, so a click moves nowhere.
    public func canvasPoint(forMinimapPoint point: BoardPoint) -> BoardPoint {
        guard let bounds, scale > 0 else { return fallbackCanvasPoint }
        return BoardPoint(
            x: bounds.minX + (point.x - origin.x) / scale,
            y: bounds.minY + (point.y - origin.y) / scale
        )
    }

    // MARK: - Reading order

    /// Rows are bands (the topmost island's height), since side-by-side islands are rarely pixel-aligned.
    private static func readingOrder(of objects: [CanvasObject]) -> [String] {
        let sorted = objects.sorted { $0.frame.minY < $1.frame.minY }
        var remaining = sorted[...]
        var order: [String] = []

        while let first = remaining.first {
            let bandEnd = first.frame.minY + max(first.frame.height, 1)
            var band: [CanvasObject] = []
            while let next = remaining.first, next.frame.minY < bandEnd {
                band.append(next)
                remaining = remaining.dropFirst()
            }
            band.sort { $0.frame.minX < $1.frame.minX }
            order.append(contentsOf: band.map(\.id))
        }
        return order
    }
}
