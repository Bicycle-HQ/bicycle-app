import Foundation
import Testing
@testable import Base
@testable import Stage

// VOI-87 S3: `BaseCanvasModel` is the base canvas's testable state — pan/zoom
// delegation to `CanvasViewport`, canvas->screen framing for islands,
// topmost-wins hit-testing, and a focus model that REJECTS pan/zoom while an
// island has focus (gestures belong to the island's interior once focused,
// not the camera). Every test here is against the model directly; no view
// involved — the view (`BaseCanvasView`) is a thin renderer of this state.

@MainActor
struct BaseCanvasModelTests {

    /// VOI-227: the camera split. `show` moves the view and hands a block on
    /// to whoever owns the surface; it never takes the trackpad. Only a click
    /// (`capture`) does that.
    @Test("show moves the camera to an address and never takes input")
    func showNeverCaptures() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 2000, y: 1500, width: 400, height: 300)),
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)
        var shown: [(Address, Emphasis)] = []
        model.onShowPart = { shown.append(($0, $1)) }
        let before = model.viewport

        #expect(model.show(Address(surface: "a", part: "p1"), emphasis: .pulse))
        #expect(model.viewport != before)
        #expect(model.focusedIslandID == nil)
        #expect(shown.map(\.0) == [Address(surface: "a", part: "p1")])
        #expect(shown.first?.1 == .pulse)

        #expect(model.show(Address(surface: "a")), "a whole island has no part to hand on")
        #expect(shown.count == 1)
        #expect(!model.show(Address(surface: "missing", part: "x")))
        #expect(shown.count == 1)
        #expect(model.focusedIslandID == nil)
    }

    /// Review of VOI-227: the old focus+reveal made a cold island live, and
    /// a show must too — an amendment's document and its block show wait in
    /// an unloaded host until the island mounts. Live without taking input.
    @Test("a shown island is kept live at overview zoom without being captured")
    func showKeepsTheIslandLive() {
        let model = BaseCanvasModel(
            viewport: CanvasViewport(offset: .zero, zoom: 0.5),
            islands: [
                Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
                Self.island(id: "b", frame: BoardRect(x: 900, y: 0, width: 400, height: 300)),
            ])
        model.viewportSize = BoardSize(width: 1000, height: 600)
        #expect(!model.keepsLive("a"))

        #expect(model.show(Address(surface: "a", part: "p1")))
        #expect(IslandHostModel.detailLevel(zoom: model.viewport.zoom, focused: model.keepsLive("a"),
                                            hasSnapshot: true) == .live)
        #expect(model.focusedIslandID == nil)
        #expect(!model.keepsLive("b"))
    }

    /// The camera belongs to the island the person clicked into or is
    /// presenting. A show for another island leaves the view and the
    /// selection alone and still hands the part on, so that island's page
    /// marks the block.
    @Test("show does not move the camera away from a captured or presented island")
    func showLeavesAHeldCameraAlone() {
        for presenting in [false, true] {
            let model = BaseCanvasModel(islands: [
                Self.island(id: "a", frame: BoardRect(x: 2000, y: 1500, width: 400, height: 300)),
                Self.island(id: "b", frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
            ])
            model.viewportSize = BoardSize(width: 1000, height: 600)
            var shown: [Address] = []
            model.onShowPart = { address, _ in shown.append(address) }
            if presenting { #expect(model.present("b")) } else { model.capture("b") }
            let before = model.viewport

            #expect(model.show(Address(surface: "a", part: "p1")))
            #expect(model.viewport == before, "presenting=\(presenting)")
            #expect(model.focusedIslandID == "b")
            #expect(model.selectedIslandID == "b")
            #expect(model.presentedIslandID == (presenting ? "b" : nil))
            #expect(shown == [Address(surface: "a", part: "p1")])
        }
    }

    @Test("presentation enlarges an island and restores the previous camera")
    func presentationRestoresCamera() {
        let island = Self.island(id: "target", frame: BoardRect(x: 500, y: 200, width: 400, height: 300))
        let before = CanvasViewport(offset: BoardPoint(x: 20, y: 30), zoom: 0.5)
        let model = BaseCanvasModel(viewport: before, islands: [island])
        var ended: String?
        model.onPresentationEnd = { ended = $0 }
        model.viewportSize = BoardSize(width: 1000, height: 700)
        #expect(model.present("target"))
        #expect(model.presentedIslandID == "target")
        #expect(model.focusedIslandID == "target")
        #expect(model.viewport.zoom > before.zoom)
        #expect(model.islands[0].frame == island.frame)
        model.unfocus()
        #expect(model.presentedIslandID == nil)
        #expect(model.focusedIslandID == nil)
        #expect(model.viewport == before)
        #expect(ended == "target")
    }

    @Test("presentation refuses missing islands and unknown viewport size")
    func presentationNeedsGeometry() {
        let model = BaseCanvasModel(islands: [Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 400, height: 300))])
        #expect(!model.present("a"))
        model.viewportSize = BoardSize(width: 800, height: 600)
        #expect(!model.present("missing"))
        #expect(model.presentedIslandID == nil)
    }

    static func island(id: String, frame: BoardRect) -> CanvasObject {
        CanvasObject(
            id: id, kind: .island, frame: frame, author: .model,
            island: CanvasObject.IslandPayload(minimized: false)
        )
    }

    // MARK: - Pan/zoom delegate to CanvasViewport

    @Test("pan(by:) delegates to CanvasViewport.panned(by:) and returns true when unfocused")
    func panDelegatesToViewport() {
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: BoardPoint(x: 10, y: 10), zoom: 2.0))
        let expected = model.viewport.panned(by: BoardSize(width: 20, height: -10))
        let didPan = model.pan(by: BoardSize(width: 20, height: -10))
        #expect(didPan)
        #expect(model.viewport == expected)
    }

    @Test("zoom(to:around:) delegates to CanvasViewport.zoomed(to:around:) and returns true when unfocused")
    func zoomDelegatesToViewport() {
        let start = CanvasViewport(offset: .zero, zoom: 1.0)
        let model = BaseCanvasModel(viewport: start)
        let expected = start.zoomed(to: 2.0, around: BoardPoint(x: 100, y: 50))
        let didZoom = model.zoom(to: 2.0, around: BoardPoint(x: 100, y: 50))
        #expect(didZoom)
        #expect(model.viewport == expected)
    }

    // MARK: - Hit-testing below the placard threshold (VOI-153)

    @Test("an island's frame is still hit at zoom 0.5, where its title bar has lifted out of the frame")
    func islandIsHitBelowThePlacardThreshold() {
        // VOI-153 lifts the title bar out of the frame below
        // `IslandHostModel.placardZoomThreshold` so the name can be read
        // unclipped. The lift is a rendering change only: the island's
        // screen frame, and therefore what a click lands on and what a drag
        // grabs, is still the canvas frame times the zoom.
        let zoom: Double = 0.5
        #expect(zoom < IslandHostModel.placardZoomThreshold, "0.5 must be inside the lifted band")

        let obj = Self.island(id: "a", frame: BoardRect(x: 100, y: 200, width: 400, height: 300))
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: .zero, zoom: zoom))
        model.islands = [obj]

        let expected = BoardRect(x: 50, y: 100, width: 200, height: 150)
        #expect(model.islandScreenFrame(obj) == expected)

        // Every corner and the centre of that frame hits the island.
        for point in [
            BoardPoint(x: expected.midX, y: expected.midY),
            BoardPoint(x: expected.minX, y: expected.minY),
            BoardPoint(x: expected.maxX - 0.5, y: expected.maxY - 0.5),
            // The top edge — where the title bar used to be, and where the
            // lifted label now sits ABOVE. The frame still owns this row.
            BoardPoint(x: expected.midX, y: expected.minY + 1),
        ] {
            #expect(model.islandAt(screenPoint: point) == "a", "missed at \(point)")
        }

        // The strip above the frame, where the lifted label draws, is not
        // part of the island's hit rect — the label is drawn outside the
        // frame, and the frame is what hit-testing answers for.
        #expect(model.islandAt(screenPoint: BoardPoint(x: expected.midX, y: expected.minY - 6)) == nil)
    }

    @Test("focus and drag still route to the island at zoom 0.5")
    func focusRoutesBelowThePlacardThreshold() {
        let obj = Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 400, height: 300))
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: .zero, zoom: 0.5))
        model.islands = [obj]

        let inside = BoardPoint(x: 60, y: 45)
        #expect(model.islandAt(screenPoint: inside) == "a")
        model.capture("a")
        #expect(model.focusedIslandID == "a")
        // Focus owns the trackpad at this zoom the same as at any other.
        #expect(model.pan(by: BoardSize(width: 10, height: 10)) == false)
    }

    // MARK: - Focus rejects pan/zoom

    @Test("pan(by:) is rejected and is a no-op while an island is focused")
    func panRejectedWhileFocused() {
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: BoardPoint(x: 3, y: 4), zoom: 1.5))
        model.capture("island-1")
        let before = model.viewport
        let didPan = model.pan(by: BoardSize(width: 50, height: 50))
        #expect(!didPan)
        #expect(model.viewport == before)
    }

    @Test("zoom(to:around:) is rejected and is a no-op while an island is focused")
    func zoomRejectedWhileFocused() {
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: .zero, zoom: 1.0))
        model.capture("island-1")
        let before = model.viewport
        let didZoom = model.zoom(to: 3.0, around: BoardPoint(x: 10, y: 10))
        #expect(!didZoom)
        #expect(model.viewport == before)
    }

    @Test("unfocus() restores pan/zoom acceptance")
    func unfocusRestoresGestures() {
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: .zero, zoom: 1.0))
        model.capture("island-1")
        model.unfocus()
        #expect(model.pan(by: BoardSize(width: 5, height: 5)))
    }

    // MARK: - Focus/unfocus state transitions

    @Test("focus(_:) sets both focusedIslandID and selectedIslandID")
    func focusSetsState() {
        let model = BaseCanvasModel()
        #expect(model.focusedIslandID == nil)
        model.capture("island-9")
        #expect(model.focusedIslandID == "island-9")
        #expect(model.selectedIslandID == "island-9")
    }

    @Test("unfocus() clears focusedIslandID")
    func unfocusClearsFocus() {
        let model = BaseCanvasModel()
        model.capture("island-9")
        model.unfocus()
        #expect(model.focusedIslandID == nil)
    }

    @Test("focusing a second island replaces the first outright, not stacks")
    func focusingReplaces() {
        let model = BaseCanvasModel()
        model.capture("a")
        model.capture("b")
        #expect(model.focusedIslandID == "b")
        #expect(model.selectedIslandID == "b")
    }

    // MARK: - islandScreenFrame

    @Test("islandScreenFrame at zoom 1 with zero offset matches the canvas frame exactly")
    func screenFrameAtZoomOne() {
        let obj = Self.island(id: "a", frame: BoardRect(x: 10, y: 20, width: 100, height: 50))
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: .zero, zoom: 1.0), islands: [obj])
        #expect(model.islandScreenFrame(obj) == BoardRect(x: 10, y: 20, width: 100, height: 50))
    }

    @Test("islandScreenFrame at zoom 2 doubles position and size relative to offset")
    func screenFrameAtZoomTwo() {
        let obj = Self.island(id: "a", frame: BoardRect(x: 10, y: 20, width: 100, height: 50))
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: .zero, zoom: 2.0), islands: [obj])
        #expect(model.islandScreenFrame(obj) == BoardRect(x: 20, y: 40, width: 200, height: 100))
    }

    @Test("islandScreenFrame at zoom 0.5 halves position and size relative to offset")
    func screenFrameAtZoomHalf() {
        let obj = Self.island(id: "a", frame: BoardRect(x: 10, y: 20, width: 100, height: 50))
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: .zero, zoom: 0.5), islands: [obj])
        #expect(model.islandScreenFrame(obj) == BoardRect(x: 5, y: 10, width: 50, height: 25))
    }

    @Test("islandScreenFrame accounts for a non-zero viewport offset")
    func screenFrameWithOffset() {
        let obj = Self.island(id: "a", frame: BoardRect(x: 10, y: 20, width: 100, height: 50))
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: BoardPoint(x: 5, y: 5), zoom: 1.0), islands: [obj])
        #expect(model.islandScreenFrame(obj) == BoardRect(x: 5, y: 15, width: 100, height: 50))
    }

    // MARK: - Hit-testing

    @Test("islandAt(screenPoint:) returns the topmost island when two overlap — topmost is LAST in array order")
    func hitTestTopmostWins() {
        let bottom = Self.island(id: "bottom", frame: BoardRect(x: 0, y: 0, width: 100, height: 100))
        let top = Self.island(id: "top", frame: BoardRect(x: 50, y: 50, width: 100, height: 100))
        let model = BaseCanvasModel(viewport: CanvasViewport(), islands: [bottom, top])
        // (75, 75) is inside both — array order says `top` (later) wins.
        #expect(model.islandAt(screenPoint: BoardPoint(x: 75, y: 75)) == "top")
    }

    @Test("islandAt(screenPoint:) returns the only island under a point that doesn't overlap another")
    func hitTestSingleIsland() {
        let bottom = Self.island(id: "bottom", frame: BoardRect(x: 0, y: 0, width: 100, height: 100))
        let top = Self.island(id: "top", frame: BoardRect(x: 50, y: 50, width: 100, height: 100))
        let model = BaseCanvasModel(viewport: CanvasViewport(), islands: [bottom, top])
        // (10, 10) is only inside `bottom`.
        #expect(model.islandAt(screenPoint: BoardPoint(x: 10, y: 10)) == "bottom")
    }

    @Test("islandAt(screenPoint:) returns nil on a miss")
    func hitTestMiss() {
        let obj = Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 10, height: 10))
        let model = BaseCanvasModel(viewport: CanvasViewport(), islands: [obj])
        #expect(model.islandAt(screenPoint: BoardPoint(x: 500, y: 500)) == nil)
    }

    @Test("islandAt(screenPoint:) ignores non-island objects in the array")
    func hitTestIgnoresNonIslands() {
        let node = CanvasObject(id: "n", kind: .node, frame: BoardRect(x: 0, y: 0, width: 100, height: 100), author: .model)
        let model = BaseCanvasModel(viewport: CanvasViewport(), islands: [node])
        #expect(model.islandAt(screenPoint: BoardPoint(x: 10, y: 10)) == nil)
    }

    @Test("islandAt(screenPoint:) respects zoom when hit-testing")
    func hitTestRespectsZoom() {
        let obj = Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 100, height: 100))
        let model = BaseCanvasModel(viewport: CanvasViewport(offset: .zero, zoom: 0.5), islands: [obj])
        // canvas frame is 100x100; at zoom 0.5 the screen frame is 50x50.
        #expect(model.islandAt(screenPoint: BoardPoint(x: 40, y: 40)) == "a")
        #expect(model.islandAt(screenPoint: BoardPoint(x: 60, y: 60)) == nil)
    }

    // MARK: - The camera's leash
    //
    // The bug these pin: the owner's canvas rendered "empty" — dot grid and
    // zoom readout and nothing else. The islands were fine; the CAMERA had
    // been panned off them, and nothing stopped it or brought it back. The
    // dot grid is infinite and the readout is screen-anchored, so both keep
    // drawing while every island sits outside the surface.

    /// The board a fresh mint produces: sketch top-left, activity and talk
    /// down the right — the diagonal layout that broke a bounding-box leash.
    static var defaultBoard: [CanvasObject] {
        [
            island(id: "island-main", frame: BoardRect(x: 40, y: 40, width: 720, height: 480)),
            island(id: "island-activity", frame: BoardRect(x: 780, y: 40, width: 300, height: 220)),
            island(id: "island-talk", frame: BoardRect(x: 780, y: 280, width: 180, height: 72)),
        ]
    }

    static let screen = BoardSize(width: 1119, height: 520)

    /// How much of `obj` is on screen, in screen points, on each axis.
    static func onScreen(_ model: BaseCanvasModel, _ obj: CanvasObject, size: BoardSize) -> BoardSize {
        let frame = model.islandScreenFrame(obj)
        let visible = frame.intersection(BoardRect(origin: .zero, size: size))
        return visible.isNull ? .zero : visible.size
    }

    @Test("a pan far past the islands still leaves one of them on screen")
    func panCannotLoseEveryIsland() {
        let model = BaseCanvasModel(islands: Self.defaultBoard)
        model.viewportSize = Self.screen

        // The gesture that produced the report: a long diagonal scroll,
        // delivered the way a trackpad delivers one — many small deltas.
        for _ in 0..<200 {
            model.pan(by: BoardSize(width: 50, height: 50))
        }

        let visible = model.islands.map { Self.onScreen(model, $0, size: Self.screen) }
        #expect(visible.contains { $0.width >= BaseCanvasModel.keepVisible
                                && $0.height >= BaseCanvasModel.keepVisible })
    }

    @Test("the leash holds in every direction, not just the one it was found in")
    func panCannotLoseEveryIslandInAnyDirection() {
        for delta in [BoardSize(width: 50, height: 50), BoardSize(width: -50, height: -50),
                      BoardSize(width: 50, height: -50), BoardSize(width: -50, height: 50),
                      BoardSize(width: 0, height: 60), BoardSize(width: 60, height: 0)] {
            let model = BaseCanvasModel(islands: Self.defaultBoard)
            model.viewportSize = Self.screen
            for _ in 0..<200 { model.pan(by: delta) }

            let visible = model.islands.map { Self.onScreen(model, $0, size: Self.screen) }
            #expect(
                visible.contains { $0.width >= BaseCanvasModel.keepVisible
                                && $0.height >= BaseCanvasModel.keepVisible },
                "every island left the screen panning by \(delta)"
            )
        }
    }

    /// The regression that a bounding-box leash passed and a person did not:
    /// the union of three islands laid out on a diagonal has empty corners,
    /// and a diagonal pan parks the camera in one. The leash has to be
    /// anchored to islands, not to the box that contains them.
    @Test("the leash keeps an ISLAND on screen, not merely a corner of their bounding box")
    func leashIsAnchoredToIslandsNotTheirBoundingBox() {
        let model = BaseCanvasModel(islands: Self.defaultBoard)
        model.viewportSize = Self.screen
        for _ in 0..<200 { model.pan(by: BoardSize(width: 50, height: 50)) }

        // The bounding box's own bottom-right corner — (1080, 520) — is where
        // a box leash would have stopped, and no island is there.
        let boxLeashOffset = BoardPoint(x: 1080 - BaseCanvasModel.keepVisible,
                                     y: 520 - BaseCanvasModel.keepVisible)
        #expect(model.viewport.offset != boxLeashOffset)

        // Concretely: the sketch island is the one still showing.
        let sketch = model.islands.first { $0.id == "island-main" }!
        let visible = Self.onScreen(model, sketch, size: Self.screen)
        #expect(visible.width >= BaseCanvasModel.keepVisible)
        #expect(visible.height >= BaseCanvasModel.keepVisible)
    }

    @Test("a pan that keeps the islands in view is passed through untouched")
    func shortPanIsNotClamped() {
        let model = BaseCanvasModel(islands: Self.defaultBoard)
        model.viewportSize = Self.screen
        let expected = model.viewport.panned(by: BoardSize(width: 30, height: 20))
        model.pan(by: BoardSize(width: 30, height: 20))
        #expect(model.viewport == expected)
    }

    @Test("zooming out to the minimum still leaves an island on screen")
    func zoomCannotLoseEveryIsland() {
        let model = BaseCanvasModel(islands: Self.defaultBoard)
        model.viewportSize = Self.screen
        for _ in 0..<200 { model.pan(by: BoardSize(width: 50, height: 50)) }
        model.zoom(to: CanvasViewport.minZoom, around: BoardPoint(x: 1000, y: 480))

        let visible = model.islands.map { Self.onScreen(model, $0, size: Self.screen) }
        #expect(visible.contains { $0.width > 0 && $0.height > 0 })
    }

    @Test("the leash is inert on a board with no islands — nothing to keep in view")
    func noIslandsMeansNoLeash() {
        let model = BaseCanvasModel()
        model.viewportSize = Self.screen
        let expected = model.viewport.panned(by: BoardSize(width: 9000, height: 9000))
        model.pan(by: BoardSize(width: 9000, height: 9000))
        #expect(model.viewport == expected)
    }

    @Test("the leash is inert before layout — a model with no viewportSize does not guess")
    func noViewportSizeMeansNoLeash() {
        let model = BaseCanvasModel(islands: Self.defaultBoard)
        // viewportSize left at .zero, as it is before the view's first layout.
        let expected = model.viewport.panned(by: BoardSize(width: 9000, height: 9000))
        model.pan(by: BoardSize(width: 9000, height: 9000))
        #expect(model.viewport == expected)
    }

    @Test("an island smaller than the leash margin is still reachable — no impossible clamp")
    func islandSmallerThanTheMarginDoesNotInvertItsBounds() {
        let tiny = Self.island(id: "tiny", frame: BoardRect(x: 0, y: 0, width: 10, height: 10))
        let model = BaseCanvasModel(islands: [tiny])
        model.viewportSize = Self.screen
        for _ in 0..<200 { model.pan(by: BoardSize(width: 50, height: 50)) }

        let visible = Self.onScreen(model, tiny, size: Self.screen)
        #expect(visible.width > 0)
        #expect(visible.height > 0)
    }

    // MARK: - Fit (VOI-154)

    // The navigator needs two camera moves `reveal` does not give it: put the
    // whole board on screen, and put ONE island on screen at a readable size.
    // Both are pure camera maths, so both are asserted here as properties of
    // the result — which axis won, where the centre landed, what is inside
    // the visible rect — rather than by re-running the same formula the
    // implementation uses, which would only assert that it equals itself.

    @Test("fitAll() zooms to the tighter axis of the padded union and centres it")
    func fitAllFitsEveryIsland() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 200, height: 200)),
            Self.island(id: "b", frame: BoardRect(x: 800, y: 400, width: 200, height: 200)),
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)

        #expect(model.fitAll())

        // The union is (0, 0, 1000 x 600); padded by `fitPadding` on each
        // side it is 1096 x 696. 600/696 is tighter than 1000/1096, so the
        // vertical axis is the one that decides the zoom.
        #expect(abs(model.viewport.zoom - 600 / 696) < 0.0001)

        let visible = model.viewport.visibleRect(viewportSize: model.viewportSize)
        #expect(abs(visible.midX - 500) < 0.0001)
        #expect(abs(visible.midY - 300) < 0.0001)
        for island in model.islands {
            #expect(visible.contains(island.frame), "\(island.id) was left outside the fitted view")
        }
    }

    @Test("fit(_:) never zooms past 1.0 — a small island fills the frame, it is not magnified")
    func fitOneIslandCapsAtOne() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 100, height: 100)),
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)

        #expect(model.fit("a"))
        #expect(model.viewport.zoom == 1.0)
        #expect(model.selectedIslandID == "a")

        let visible = model.viewport.visibleRect(viewportSize: model.viewportSize)
        #expect(abs(visible.midX - 50) < 0.0001)
        #expect(abs(visible.midY - 50) < 0.0001)
    }

    @Test("fit(_:) zooms out when the island is larger than the viewport")
    func fitOneLargeIslandZoomsOut() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 2000, height: 1000)),
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)

        #expect(model.fit("a"))
        // Padded to 2096 x 1096: 1000/2096 is tighter than 600/1096.
        #expect(abs(model.viewport.zoom - 1000 / 2096) < 0.0001)
    }

    @Test("fitAll() and fit(_:) are rejected while an island is focused")
    func fitRejectedWhileFocused() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 200, height: 200)),
            Self.island(id: "b", frame: BoardRect(x: 800, y: 400, width: 200, height: 200)),
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)
        model.capture("a")
        let before = model.viewport

        #expect(model.fitAll() == false)
        #expect(model.viewport == before)
        #expect(model.fit("b") == false)
        #expect(model.viewport == before)
        #expect(model.selectedIslandID == "a", "a rejected fit does not move the selection either")
    }

    @Test("fit is inert on the camera before layout, but fit(_:) still selects")
    func fitIsInertWithoutAViewportSize() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 200, height: 200)),
        ])
        // viewportSize left at .zero, as it is before the view's first layout.
        let before = model.viewport

        #expect(model.fitAll())
        #expect(model.viewport == before)
        #expect(model.fit("a"))
        #expect(model.viewport == before)
        #expect(model.selectedIslandID == "a")
    }

    @Test("fitAll() returns false on a board with no islands, and fit(_:) on one that is not there")
    func fitWithNothingToFit() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 200, height: 200)),
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)
        let before = model.viewport

        #expect(model.fit("nope") == false)
        #expect(model.viewport == before)
        #expect(model.selectedIslandID == nil)

        let empty = BaseCanvasModel()
        empty.viewportSize = BoardSize(width: 1000, height: 600)
        #expect(empty.fitAll() == false)
    }

    @Test("fitAll() ignores objects that are not islands")
    func fitAllIgnoresNonIslands() {
        let edge = CanvasObject(
            id: "edge", kind: .edge,
            frame: BoardRect(x: 5000, y: 5000, width: 10, height: 10), author: .model
        )
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 0, y: 0, width: 200, height: 200)),
            edge,
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)

        #expect(model.fitAll())
        let visible = model.viewport.visibleRect(viewportSize: model.viewportSize)
        #expect(abs(visible.midX - 100) < 0.0001)
        #expect(abs(visible.midY - 100) < 0.0001)
    }

    // MARK: - Navigator map clicks (VOI-154)

    @Test("centre(on:) keeps zoom, centres the requested map point, and respects the camera leash")
    func centreFromNavigatorMap() {
        let island = Self.island(id: "a", frame: BoardRect(x: 800, y: 400, width: 400, height: 300))
        let model = BaseCanvasModel(
            viewport: CanvasViewport(offset: .zero, zoom: 0.5),
            islands: [island]
        )
        model.viewportSize = BoardSize(width: 400, height: 300)

        #expect(model.centre(on: BoardPoint(x: 1000, y: 550)))
        #expect(model.viewport.zoom == 0.5)
        let visible = model.viewport.visibleRect(viewportSize: model.viewportSize)
        #expect(visible.midX == 1000)
        #expect(visible.midY == 550)

        model.capture("a")
        let before = model.viewport
        #expect(model.centre(on: .zero) == false)
        #expect(model.viewport == before)
    }

    @Test("centre(on:) does not guess a camera offset before layout")
    func centreNeedsViewportSize() {
        let model = BaseCanvasModel()
        let before = model.viewport
        #expect(model.centre(on: BoardPoint(x: 100, y: 100)) == false)
        #expect(model.viewport == before)
    }
}

// VOI-229 S2 fix round: the island in view, for the voice model's cue table.
// A held camera (a click or a presentation) keeps the island it holds in view
// while a show elsewhere only marks its block (owner's ruling Q5), so the
// holder comes first; a reveal puts an island under the eye and says so.
extension BaseCanvasModelTests {

    @Test("island in view: the presented or captured island holds over a show elsewhere")
    func islandInViewFollowsTheHeldCamera() {
        for presenting in [false, true] {
            let model = BaseCanvasModel(islands: [
                Self.island(id: "a", frame: BoardRect(x: 2000, y: 1500, width: 400, height: 300)),
                Self.island(id: "b", frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
            ])
            model.viewportSize = BoardSize(width: 1000, height: 600)
            var told: [String?] = []
            model.onIslandInViewChange = { told.append($0) }
            if presenting { #expect(model.present("b")) } else { model.capture("b") }
            #expect(model.show(Address(surface: "a", part: "p1")))
            #expect(model.islandInViewID == "b", "presenting=\(presenting)")
            #expect(told.last == "b", "presenting=\(presenting): \(told)")
        }
    }

    @Test("island in view: a show with the camera free, and a reveal, put that island in view")
    func islandInViewFollowsShowAndReveal() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 2000, y: 1500, width: 400, height: 300)),
            Self.island(id: "b", frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)
        var told: [String?] = []
        model.onIslandInViewChange = { told.append($0) }
        #expect(model.show(Address(surface: "a", part: "p1")))
        #expect(model.islandInViewID == "a")
        #expect(model.reveal("b"))
        #expect(model.islandInViewID == "b")
        #expect(told.last == "b", "a reveal tells the mirror: \(told)")
        #expect(model.focusedIslandID == nil, "a reveal still does not take input")
    }
}

// VOI-229 fix round 2, item 3: the island in view follows the camera. A fit
// to one island puts it in view; a pan, zoom, centre or whole-board fit moves
// off whatever reveal or fit put there.
extension BaseCanvasModelTests {

    @Test("island in view: fit(id) puts that island in view")
    func islandInViewFollowsFit() {
        let model = BaseCanvasModel(islands: [
            Self.island(id: "a", frame: BoardRect(x: 2000, y: 1500, width: 400, height: 300)),
            Self.island(id: "b", frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
        ])
        model.viewportSize = BoardSize(width: 1000, height: 600)
        var told: [String?] = []
        model.onIslandInViewChange = { told.append($0) }
        #expect(model.reveal("b"))
        #expect(model.fit("a"))
        #expect(model.islandInViewID == "a")
        #expect(told.last == "a", "\(told)")
    }

    @Test("island in view: a pan, zoom, centre or fit of the whole board clears a revealed island")
    func cameraMovesClearTheRevealedIsland() {
        let moves: [(String, (BaseCanvasModel) -> Bool)] = [
            ("pan", { $0.pan(by: BoardSize(width: 40, height: 0)) }),
            ("zoom", { $0.zoom(to: 0.8, around: .zero) }),
            ("centre", { $0.centre(on: BoardPoint(x: 10, y: 10)) }),
            ("fitAll", { $0.fitAll() }),
        ]
        for (name, move) in moves {
            let model = BaseCanvasModel(islands: [
                Self.island(id: "a", frame: BoardRect(x: 2000, y: 1500, width: 400, height: 300)),
                Self.island(id: "b", frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
            ])
            model.viewportSize = BoardSize(width: 1000, height: 600)
            var told: [String?] = []
            model.onIslandInViewChange = { told.append($0) }
            #expect(model.reveal("a"))
            #expect(move(model), "\(name)")
            #expect(model.islandInViewID == nil, "\(name)")
            #expect(told.last == .some(nil), "\(name): \(told)")
        }
    }
}
