import Foundation
import Testing
@testable import Base
@testable import Stage

/// VOI-280 ruling: a screen-edge gaze always pans the canvas, even with an
/// island focused, and that pan unfocuses the island. `pan(by:)` keeps its
/// guard for every other caller.
@MainActor
struct GazePanTests {

    private func model() -> BaseCanvasModel {
        BaseCanvasModel(islands: [
            BaseCanvasModelTests.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
        ])
    }

    @Test("gazePan unfocuses a focused island, then pans")
    func gazePanUnfocusesThenPans() {
        let model = model()
        model.capture("a")
        let expected = model.viewport.panned(by: BoardSize(width: 30, height: 0))
        #expect(model.gazePan(by: BoardSize(width: 30, height: 0)))
        #expect(model.focusedIslandID == nil)
        #expect(model.viewport == expected)
    }

    @Test("pan(by:) still refuses while an island is focused")
    func plainPanStillRefuses() {
        let model = model()
        model.capture("a")
        let before = model.viewport
        #expect(!model.pan(by: BoardSize(width: 30, height: 0)))
        #expect(model.focusedIslandID == "a")
        #expect(model.viewport == before)
    }

    @Test("gazePan with nothing focused is a plain pan")
    func gazePanUnfocused() {
        let model = model()
        let expected = model.viewport.panned(by: BoardSize(width: 0, height: -12))
        #expect(model.gazePan(by: BoardSize(width: 0, height: -12)))
        #expect(model.viewport == expected)
    }
}
