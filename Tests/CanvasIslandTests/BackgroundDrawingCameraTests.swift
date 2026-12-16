import Testing
@testable import Stage

/// Board 704797c3 (2026-11-10): the architecture map, drawn when the deep run
/// wrote it 46 s in, took the camera from the island being read.
struct BackgroundDrawingCameraTests {
    typealias Camera = BoardCanvasCoordinator.BackgroundDrawingCamera
    let sketch = "island-main"

    @Test("an island being presented keeps the camera; the map is drawn in place")
    func presentedIslandKeepsCamera() {
        #expect(Camera.decide(presented: "answer-arch", sketch: sketch, busy: false, firstDraw: true) == .stay)
    }

    @Test("the voice speaking or a walk playing keeps the camera")
    func busyKeepsCamera() {
        #expect(Camera.decide(presented: nil, sketch: sketch, busy: true, firstDraw: true) == .stay)
    }

    @Test("with the sketch already shown, the new map is refitted, not taken")
    func sketchShownRefits() {
        #expect(Camera.decide(presented: sketch, sketch: sketch, busy: true, firstDraw: false) == .refit)
    }

    @Test("an idle board brings a new map into view")
    func idleBoardTakes() {
        #expect(Camera.decide(presented: nil, sketch: sketch, busy: false, firstDraw: true) == .take)
    }

    @Test("a redraw of a map already drawn never moves the camera")
    func redrawStays() {
        #expect(Camera.decide(presented: nil, sketch: sketch, busy: false, firstDraw: false) == .stay)
    }
}
