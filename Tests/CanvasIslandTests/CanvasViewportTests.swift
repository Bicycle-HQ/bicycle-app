import Base
import Foundation
import Testing
@testable import Stage

// VOI-87 S1: `CanvasViewport` is the board's pan/zoom state, pure value math
// with no view underneath it — every screen<->canvas conversion the eventual
// renderer needs goes through this type, so its correctness is judged
// entirely against the zoom-around-cursor invariant: the canvas point under
// the cursor must not move when the cursor is what you zoomed around. These
// tests are property-style, walking a grid of points and zoom levels rather
// than checking one hand-picked case, because the invariant has to hold
// EVERYWHERE, not just at the origin.

@Suite("CanvasViewport — pan/zoom math with the cursor-anchor invariant")
struct CanvasViewportTests {

    /// Floating-point epsilon for point/rect comparisons. `toScreen` and
    /// `toCanvas` both multiply and divide by `zoom`, and `zoomed(to:around:)`
    /// does both in the course of solving for the new offset — each of those
    /// operations can round at the ULP level, so two values that are
    /// mathematically identical can differ by a few times `Double.ulpOfOne`
    /// after a round trip. `1e-9` is many orders of magnitude below a
    /// perceptible screen distance and many orders above float rounding
    /// noise, so it catches real bugs without ever tripping on rounding.
    static let epsilon: Double = 1e-9

    static func approxEqual(_ a: Double, _ b: Double) -> Bool {
        abs(a - b) < epsilon
    }

    static func approxEqual(_ a: BoardPoint, _ b: BoardPoint) -> Bool {
        approxEqual(a.x, b.x) && approxEqual(a.y, b.y)
    }

    static func approxEqual(_ a: BoardRect, _ b: BoardRect) -> Bool {
        approxEqual(a.origin, b.origin)
            && approxEqual(a.width, b.width)
            && approxEqual(a.height, b.height)
    }

    static let gridPoints: [BoardPoint] = {
        var points: [BoardPoint] = []
        for x in stride(from: -100.0, through: 100.0, by: 25.0) {
            for y in stride(from: -100.0, through: 100.0, by: 25.0) {
                points.append(BoardPoint(x: x, y: y))
            }
        }
        return points
    }()

    static let zoomLevels: [Double] = [0.45, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0]

    static let offsets: [BoardPoint] = [
        .zero,
        BoardPoint(x: 37.5, y: -12.25),
        BoardPoint(x: -500, y: 1000),
    ]

    // MARK: - Round trip: toScreen ∘ toCanvas and toCanvas ∘ toScreen

    @Test("toCanvas(toScreen(p)) == p across a grid of points, zooms, and offsets")
    func toScreenThenToCanvasIsIdentity() {
        for offset in Self.offsets {
            for zoom in Self.zoomLevels {
                let viewport = CanvasViewport(offset: offset, zoom: zoom)
                for point in Self.gridPoints {
                    let roundTripped = viewport.toCanvas(viewport.toScreen(point))
                    #expect(
                        Self.approxEqual(roundTripped, point),
                        "offset=\(offset) zoom=\(zoom) point=\(point) roundTripped=\(roundTripped)"
                    )
                }
            }
        }
    }

    @Test("toScreen(toCanvas(p)) == p across a grid of points, zooms, and offsets")
    func toCanvasThenToScreenIsIdentity() {
        for offset in Self.offsets {
            for zoom in Self.zoomLevels {
                let viewport = CanvasViewport(offset: offset, zoom: zoom)
                for point in Self.gridPoints {
                    let roundTripped = viewport.toScreen(viewport.toCanvas(point))
                    #expect(
                        Self.approxEqual(roundTripped, point),
                        "offset=\(offset) zoom=\(zoom) point=\(point) roundTripped=\(roundTripped)"
                    )
                }
            }
        }
    }

    // MARK: - Zoom-around-cursor invariant

    @Test("zooming around a screen point leaves the canvas point under it unmoved")
    func zoomAroundCursorPreservesAnchor() {
        let screenPoints = Self.gridPoints // reuse the grid as candidate cursor positions
        for offset in Self.offsets {
            for startZoom in Self.zoomLevels {
                let viewport = CanvasViewport(offset: offset, zoom: startZoom)
                for screenPoint in screenPoints {
                    let anchorBefore = viewport.toCanvas(screenPoint)
                    for targetZoom in Self.zoomLevels {
                        let zoomed = viewport.zoomed(to: targetZoom, around: screenPoint)
                        let anchorAfter = zoomed.toCanvas(screenPoint)
                        #expect(
                            Self.approxEqual(anchorBefore, anchorAfter),
                            "offset=\(offset) startZoom=\(startZoom) targetZoom=\(targetZoom) screenPoint=\(screenPoint)"
                        )
                    }
                }
            }
        }
    }

    @Test("zooming around a cursor still preserves the anchor when the target zoom is out of bounds")
    func zoomAroundCursorPreservesAnchorAtClampBounds() {
        let outOfBoundsTargets: [Double] = [-10, 0, 0.0001, 0.24, 4.01, 10, 1000]
        let screenPoint = BoardPoint(x: 42, y: -17)
        let viewport = CanvasViewport(offset: BoardPoint(x: 5, y: 5), zoom: 1.0)
        let anchorBefore = viewport.toCanvas(screenPoint)
        for target in outOfBoundsTargets {
            let zoomed = viewport.zoomed(to: target, around: screenPoint)
            #expect(zoomed.zoom >= CanvasViewport.minZoom && zoomed.zoom <= CanvasViewport.maxZoom)
            let anchorAfter = zoomed.toCanvas(screenPoint)
            #expect(
                Self.approxEqual(anchorBefore, anchorAfter),
                "target=\(target) resultingZoom=\(zoomed.zoom) anchorBefore=\(anchorBefore) anchorAfter=\(anchorAfter)"
            )
        }
    }

    // MARK: - Zoom clamping

    @Test("zoom is clamped to [minZoom, maxZoom] on construction")
    func zoomClampsOnInit() {
        #expect(CanvasViewport(zoom: 0.0).zoom == CanvasViewport.minZoom)
        #expect(CanvasViewport(zoom: -5).zoom == CanvasViewport.minZoom)
        #expect(CanvasViewport(zoom: 0.45).zoom == 0.45)
        #expect(CanvasViewport(zoom: 4.0).zoom == 4.0)
        #expect(CanvasViewport(zoom: 100).zoom == CanvasViewport.maxZoom)
    }

    // MARK: - The floor (VOI-153)

    @Test("the zoom floor is 45%, and nothing below it is reachable")
    func zoomFloorIsFortyFivePercent() {
        #expect(CanvasViewport.minZoom == 0.45)
        for zoom in [0.45, 0.5, 0.59, 0.6] as [Double] {
            #expect(CanvasViewport(zoom: zoom).zoom == zoom, "\(zoom) should be reachable")
        }
        for zoom in [0.44, 0.25, 0.1] as [Double] {
            #expect(CanvasViewport(zoom: zoom).zoom == 0.45, "\(zoom) should clamp to the floor")
        }
    }

    @Test("zooming around a cursor preserves the anchor down at the new floor")
    func zoomAroundCursorPreservesAnchorAtTheFloor() {
        let screenPoint = BoardPoint(x: 120, y: 80)
        let viewport = CanvasViewport(offset: BoardPoint(x: -40, y: 25), zoom: 1.0)
        let anchorBefore = viewport.toCanvas(screenPoint)
        for target in [0.45, 0.3, 0.1] as [Double] {
            let zoomed = viewport.zoomed(to: target, around: screenPoint)
            #expect(zoomed.zoom >= CanvasViewport.minZoom)
            #expect(Self.approxEqual(anchorBefore, zoomed.toCanvas(screenPoint)))
        }
    }

    // MARK: - Dot grid spacing

    @Test("the dot grid doubles its canvas spacing under 30% and doubles again under 15%")
    func dotSpacingSteps() {
        let base: Double = 24
        #expect(CanvasViewport.dotSpacing(base: base, forZoom: 1.0) == 24)
        #expect(CanvasViewport.dotSpacing(base: base, forZoom: 0.5) == 24)
        #expect(CanvasViewport.dotSpacing(base: base, forZoom: 0.3) == 24, "the step is exclusive")
        #expect(CanvasViewport.dotSpacing(base: base, forZoom: 0.299) == 48)
        #expect(CanvasViewport.dotSpacing(base: base, forZoom: 0.2) == 48)
        #expect(CanvasViewport.dotSpacing(base: base, forZoom: 0.15) == 48, "the step is exclusive")
        #expect(CanvasViewport.dotSpacing(base: base, forZoom: 0.149) == 96)
        #expect(CanvasViewport.dotSpacing(base: base, forZoom: 0.1) == 96)
    }

    @Test("dot spacing on screen stays readable across the whole zoom range")
    func dotSpacingStaysReadableOnScreen() {
        let base: Double = 24
        var zoom = CanvasViewport.minZoom
        while zoom <= CanvasViewport.maxZoom {
            let screenSpacing = CanvasViewport.dotSpacing(base: base, forZoom: zoom) * zoom
            #expect(screenSpacing >= 7, "zoom \(zoom) gave \(screenSpacing) points between dots")
            zoom += 0.01
        }
    }

    @Test("zoomed(to:around:) clamps the resulting zoom to [minZoom, maxZoom]")
    func zoomedClampsResultingZoom() {
        let viewport = CanvasViewport(offset: .zero, zoom: 1.0)
        let tooLow = viewport.zoomed(to: 0.001, around: .zero)
        let tooHigh = viewport.zoomed(to: 999, around: .zero)
        #expect(tooLow.zoom == CanvasViewport.minZoom)
        #expect(tooHigh.zoom == CanvasViewport.maxZoom)
    }

    // MARK: - Pan then zoom then pan composition

    @Test("pan, then zoom-around-cursor, then pan again — anchor invariant still holds mid-chain")
    func panZoomPanComposition() {
        var viewport = CanvasViewport(offset: BoardPoint(x: 10, y: 20), zoom: 1.0)

        viewport = viewport.panned(by: BoardSize(width: 100, height: -50))

        let cursor = BoardPoint(x: 30, y: 40)
        let anchorBefore = viewport.toCanvas(cursor)
        viewport = viewport.zoomed(to: 2.0, around: cursor)
        let anchorAfterZoom = viewport.toCanvas(cursor)
        #expect(Self.approxEqual(anchorBefore, anchorAfterZoom))

        viewport = viewport.panned(by: BoardSize(width: -30, height: 15))

        // The cursor point should have moved AWAY from the anchor after this
        // second pan (panning is not a no-op) — the invariant only promises
        // the anchor holds at the moment of the zoom, not forever after
        // further panning.
        let anchorAfterSecondPan = viewport.toCanvas(cursor)
        #expect(!Self.approxEqual(anchorBefore, anchorAfterSecondPan))

        // But the round trip must still hold after the whole chain.
        let roundTripped = viewport.toCanvas(viewport.toScreen(cursor))
        #expect(Self.approxEqual(roundTripped, cursor))
    }

    @Test("panned(by:) moves offset by screenDelta / zoom")
    func pannedMovesOffsetByDeltaOverZoom() {
        let viewport = CanvasViewport(offset: BoardPoint(x: 10, y: 10), zoom: 2.0)
        let panned = viewport.panned(by: BoardSize(width: 20, height: -10))
        #expect(Self.approxEqual(panned.offset, BoardPoint(x: 20, y: 5)))
        #expect(panned.zoom == viewport.zoom)
    }

    // MARK: - visibleRect

    @Test("visibleRect at zoom 1 matches the viewport size exactly, anchored at offset")
    func visibleRectAtZoomOne() {
        let viewport = CanvasViewport(offset: BoardPoint(x: 5, y: 7), zoom: 1.0)
        let rect = viewport.visibleRect(viewportSize: BoardSize(width: 800, height: 600))
        #expect(Self.approxEqual(rect, BoardRect(x: 5, y: 7, width: 800, height: 600)))
    }

    @Test("visibleRect at zoom 2 is half the viewport size in canvas space")
    func visibleRectAtZoomTwo() {
        let viewport = CanvasViewport(offset: BoardPoint(x: 0, y: 0), zoom: 2.0)
        let rect = viewport.visibleRect(viewportSize: BoardSize(width: 800, height: 600))
        #expect(Self.approxEqual(rect, BoardRect(x: 0, y: 0, width: 400, height: 300)))
    }

    @Test("visibleRect at zoom 0.5 is double the viewport size in canvas space")
    func visibleRectAtZoomHalf() {
        let viewport = CanvasViewport(offset: BoardPoint(x: -10, y: -20), zoom: 0.5)
        let rect = viewport.visibleRect(viewportSize: BoardSize(width: 800, height: 600))
        #expect(Self.approxEqual(rect, BoardRect(x: -10, y: -20, width: 1600, height: 1200)))
    }

    // MARK: - Equatable

    @Test("two viewports with identical offset and zoom are equal")
    func equatableHoldsOnIdenticalValues() {
        let a = CanvasViewport(offset: BoardPoint(x: 1, y: 2), zoom: 1.5)
        let b = CanvasViewport(offset: BoardPoint(x: 1, y: 2), zoom: 1.5)
        #expect(a == b)
    }
}
