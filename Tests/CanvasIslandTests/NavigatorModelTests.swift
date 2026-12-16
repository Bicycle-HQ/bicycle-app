import Foundation
import Testing

@testable import Base
@testable import Stage

// VOI-154: the navigator's minimap is a second, tiny projection of the same
// board the canvas is drawing — islands as rectangles, the camera as an
// outline. Every part of that projection is arithmetic on the island frames
// and the viewport, so it lives here rather than inside a SwiftUI `Canvas`
// closure where nothing could reach it.
//
// The numbers below are chosen so the scale comes out exact (0.5, 0.25)
// rather than as a repeating fraction. That is not a convenience: a test
// that has to spell `min(200/496, 100/196)` to state its expectation is
// re-running the implementation, and would pass against a wrong one.

@Suite("Navigator minimap projection")
struct NavigatorModelTests {

    static func island(id: String, label: String? = nil, frame: BoardRect) -> CanvasObject {
        CanvasObject(
            id: id, kind: .island, frame: frame, label: label, author: .model,
            island: CanvasObject.IslandPayload(minimized: false)
        )
    }

    /// Two islands whose union is 304 x 104, so the padded bounds are exactly
    /// 400 x 200 and fit a 200 x 100 minimap at scale 0.5 with no letterbox.
    static let evenBoard = [
        island(id: "a", label: "Sketch", frame: BoardRect(x: 0, y: 0, width: 100, height: 100)),
        island(id: "b", label: "Talk", frame: BoardRect(x: 204, y: 4, width: 100, height: 100)),
    ]

    static let minimap = BoardSize(width: 200, height: 100)

    static func navigator(
        _ islands: [CanvasObject],
        viewport: CanvasViewport = CanvasViewport(),
        viewportSize: BoardSize = BoardSize(width: 200, height: 100),
        minimapSize: BoardSize = NavigatorModelTests.minimap
    ) -> NavigatorModel {
        NavigatorModel(
            islands: islands, viewport: viewport,
            viewportSize: viewportSize, minimapSize: minimapSize
        )
    }

    // MARK: - Bounds

    @Test("bounds is the union of the island frames, padded the same way a fit is")
    func boundsIsThePaddedUnion() {
        let nav = Self.navigator(Self.evenBoard)
        let pad = BaseCanvasModel.fitPadding
        #expect(nav.bounds == BoardRect(x: -pad, y: -pad, width: 304 + 2 * pad, height: 104 + 2 * pad))
    }

    @Test("bounds is nil on a board with no islands, and non-islands do not count")
    func boundsIsNilWithNothingToShow() {
        #expect(Self.navigator([]).bounds == nil)

        let edge = CanvasObject(
            id: "edge", kind: .edge,
            frame: BoardRect(x: 0, y: 0, width: 10, height: 10), author: .model
        )
        #expect(Self.navigator([edge]).bounds == nil)
    }

    // MARK: - Island rects

    @Test("island rects are the canvas frames scaled into minimap points")
    func islandRectsAreScaled() {
        let nav = Self.navigator(Self.evenBoard)
        #expect(nav.islandRects.count == 2)

        // Scale 0.5, and the padded bounds fill the box exactly, so the
        // origin shift is the padding alone.
        let a = nav.islandRects[0]
        #expect(a.id == "a")
        #expect(a.label == "Sketch")
        #expect(a.rect == BoardRect(x: 24, y: 24, width: 50, height: 50))

        let b = nav.islandRects[1]
        #expect(b.id == "b")
        #expect(b.rect == BoardRect(x: 126, y: 26, width: 50, height: 50))
    }

    @Test("an island with no label is listed as Island rather than as its id")
    func unlabelledIslandGetsAName() {
        let nav = Self.navigator([
            Self.island(id: "01J8ZK", frame: BoardRect(x: 0, y: 0, width: 100, height: 100))
        ])
        #expect(nav.islandRects.first?.label == "Island")
    }

    @Test("a board taller than the minimap is letterboxed, not stretched")
    func projectionPreservesAspect() {
        // Union 304 x 304 -> padded 400 x 400 into a 200 x 100 box: the
        // height decides the scale (0.25) and the 100-point-wide drawing is
        // centred in the 200-point box.
        let nav = Self.navigator([
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 100, height: 100)),
            Self.island(id: "b", frame: BoardRect(x: 204, y: 204, width: 100, height: 100)),
        ])
        #expect(nav.islandRects[0].rect == BoardRect(x: 62, y: 12, width: 25, height: 25))
        #expect(nav.islandRects[1].rect == BoardRect(x: 113, y: 63, width: 25, height: 25))
    }

    // MARK: - The camera outline

    @Test("the viewport rect is the visible canvas rect in minimap points")
    func viewportRectTracksTheCamera() {
        let nav = Self.navigator(Self.evenBoard)
        // Visible rect (0, 0, 200 x 100) at scale 0.5, shifted by the padding.
        #expect(nav.viewportRect == BoardRect(x: 24, y: 24, width: 100, height: 50))
    }

    @Test("zooming in shrinks the camera outline")
    func viewportRectShrinksOnZoomIn() {
        let nav = Self.navigator(
            Self.evenBoard,
            viewport: CanvasViewport(offset: .zero, zoom: 2.0)
        )
        #expect(nav.viewportRect == BoardRect(x: 24, y: 24, width: 50, height: 25))
    }

    // MARK: - Tapping the minimap

    @Test("a minimap point maps back to the canvas point it was drawn from")
    func minimapPointsMapBackToCanvas() {
        let nav = Self.navigator(Self.evenBoard)
        #expect(nav.canvasPoint(forMinimapPoint: BoardPoint(x: 24, y: 24)) == BoardPoint(x: 0, y: 0))
        #expect(nav.canvasPoint(forMinimapPoint: BoardPoint(x: 126, y: 26)) == BoardPoint(x: 204, y: 4))
        // The centre of the box is the centre of the padded bounds.
        #expect(nav.canvasPoint(forMinimapPoint: BoardPoint(x: 100, y: 50)) == BoardPoint(x: 152, y: 52))
    }

    @Test("the letterboxed projection inverts too, gutter and all")
    func minimapPointsMapBackUnderLetterboxing() {
        let nav = Self.navigator([
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 100, height: 100)),
            Self.island(id: "b", frame: BoardRect(x: 204, y: 204, width: 100, height: 100)),
        ])
        #expect(nav.canvasPoint(forMinimapPoint: BoardPoint(x: 62, y: 12)) == BoardPoint(x: 0, y: 0))
    }

    // MARK: - Reading order

    @Test("islands read top-to-bottom, and left-to-right within a row")
    func readingOrderBandsRows() {
        // `c` sits 10 units below `a`'s top edge, which is well inside a's
        // own height, so the two are one row and order left-to-right. `b` is
        // a row below both.
        let nav = Self.navigator([
            Self.island(id: "c", frame: BoardRect(x: 500, y: 10, width: 100, height: 100)),
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 100, height: 100)),
            Self.island(id: "b", frame: BoardRect(x: 0, y: 300, width: 100, height: 100)),
        ])
        #expect(nav.readingOrder == ["a", "c", "b"])
    }

    @Test("a board laid out in one column reads straight down")
    func readingOrderDownAColumn() {
        let nav = Self.navigator([
            Self.island(id: "bottom", frame: BoardRect(x: 0, y: 400, width: 100, height: 100)),
            Self.island(id: "top", frame: BoardRect(x: 0, y: 0, width: 100, height: 100)),
            Self.island(id: "middle", frame: BoardRect(x: 0, y: 200, width: 100, height: 100)),
        ])
        #expect(nav.readingOrder == ["top", "middle", "bottom"])
    }

    @Test("reading order lists every island exactly once and nothing else")
    func readingOrderIsATotalOrder() {
        let edge = CanvasObject(
            id: "edge", kind: .edge,
            frame: BoardRect(x: 0, y: 0, width: 10, height: 10), author: .model
        )
        let nav = Self.navigator(Self.evenBoard + [edge])
        #expect(nav.readingOrder.sorted() == ["a", "b"])
    }

    // MARK: - Degenerate inputs

    @Test("a minimap with no size projects nothing rather than dividing by zero")
    func zeroSizedMinimapIsEmpty() {
        let nav = Self.navigator(Self.evenBoard, minimapSize: .zero)
        #expect(nav.islandRects.isEmpty)
        #expect(nav.viewportRect == .zero)
        #expect(nav.readingOrder == ["a", "b"], "the list still has an order even with nothing drawn")
    }

    @Test("a board with no islands draws no rects and no camera outline")
    func emptyBoardProjectsNothing() {
        let nav = Self.navigator([])
        #expect(nav.islandRects.isEmpty)
        #expect(nav.viewportRect == .zero)
        #expect(nav.readingOrder.isEmpty)
    }
}
