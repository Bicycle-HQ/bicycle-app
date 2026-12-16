import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Stage

// VOI-87 S4: island chrome gestures (drag, resize, minimize) turned into
// `CanvasWrite`s, driven against a REAL `CanvasDocument` — never a fake or a
// mocked `ApplyResult` — so the rebase tests exercise the actual optimistic-
// concurrency check in `CanvasDocument.apply`, not a stand-in for it.

/// Wraps a real `CanvasDocument` behind the `(String) -> CanvasObject?` /
/// `(CanvasWrite) -> ApplyResult` seam `IslandFrameController` takes, and
/// records every write it forwards — the harness a test needs to assert
/// both the document's end state AND how many times, and with what, the
/// controller actually called the write seam.
private final class DocumentHarness {
    var document: CanvasDocument
    private(set) var writes: [CanvasWrite] = []

    /// Fires once, immediately before the NEXT write reaches the document —
    /// after the controller has already read the object and formed its
    /// write, exactly where a real race would land. Lets a test simulate
    /// "something else wrote first" for a gesture (`toggleMinimized`) that
    /// has no begin/end split to inject a conflict between.
    var injectBeforeNextWrite: (() -> Void)?

    init(objects: [String: CanvasObject] = [:]) {
        document = CanvasDocument(objects: objects)
    }

    func read(_ id: String) -> CanvasObject? { document[id] }

    func write(_ write: CanvasWrite) -> ApplyResult {
        if let inject = injectBeforeNextWrite {
            injectBeforeNextWrite = nil
            inject()
        }
        writes.append(write)
        return document.apply(write)
    }

    func controller() -> IslandFrameController {
        IslandFrameController(read: read, write: write)
    }
}

private func islandObject(
    id: String = "isl-1",
    frame: BoardRect = BoardRect(x: 100, y: 100, width: 400, height: 300),
    minimized: Bool = false,
    revision: Int = 0,
    author: CanvasObject.Author = .model,
    label: String? = nil
) -> CanvasObject {
    CanvasObject(
        id: id, kind: .island, frame: frame, label: label, revision: revision, author: author,
        island: CanvasObject.IslandPayload(minimized: minimized)
    )
}

@Suite("IslandFrameController")
struct IslandFrameControllerTests {

    // MARK: - Drag

    @Test("endDrag emits exactly one write, authored .user, at the gesture's baseRevision")
    func endDragEmitsOneWrite() {
        let harness = DocumentHarness(objects: ["isl-1": islandObject(revision: 3)])
        let controller = harness.controller()

        controller.beginDrag(id: "isl-1")
        controller.drag(to: BoardPoint(x: 130, y: 150))
        controller.drag(to: BoardPoint(x: 160, y: 210))
        controller.endDrag()

        #expect(harness.writes.count == 1)
        #expect(harness.writes[0].author == .user)
        #expect(harness.writes[0].baseRevision == 3)

        let moved = harness.document["isl-1"]!
        // Pointer moved (160,210) - (130,150) = (30,60) from the anchor
        // (the FIRST drag(to:) call), applied to the original origin
        // (100,100).
        #expect(moved.frame == BoardRect(x: 130, y: 160, width: 400, height: 300))
        #expect(moved.author == .user)
        #expect(moved.revision == 4)
    }

    @Test("no writes happen during a live drag — only endDrag reaches the write seam")
    func noWritesDuringLiveDrag() {
        let harness = DocumentHarness(objects: ["isl-1": islandObject()])
        let controller = harness.controller()

        controller.beginDrag(id: "isl-1")
        #expect(harness.writes.isEmpty)
        controller.drag(to: BoardPoint(x: 105, y: 105))
        #expect(harness.writes.isEmpty)
        controller.drag(to: BoardPoint(x: 140, y: 180))
        #expect(harness.writes.isEmpty)
        // The document itself must be untouched too, not just un-written-to.
        #expect(harness.document["isl-1"]!.frame == BoardRect(x: 100, y: 100, width: 400, height: 300))

        controller.endDrag()
        #expect(harness.writes.count == 1)
    }

    @Test("overlayFrame reports the live drag frame, and nothing once the gesture ends")
    func overlayFrameDuringDrag() {
        let harness = DocumentHarness(objects: ["isl-1": islandObject()])
        let controller = harness.controller()

        #expect(controller.overlayFrame(for: "isl-1") == nil)
        controller.beginDrag(id: "isl-1")
        controller.drag(to: BoardPoint(x: 100, y: 100))
        controller.drag(to: BoardPoint(x: 120, y: 90))
        #expect(controller.overlayFrame(for: "isl-1") == BoardRect(x: 120, y: 90, width: 400, height: 300))
        controller.endDrag()
        #expect(controller.overlayFrame(for: "isl-1") == nil)
    }

    @Test("a minimized island still drags — the payload is untouched by the frame write")
    func minimizedIslandDragStillWorks() {
        let harness = DocumentHarness(objects: ["isl-1": islandObject(minimized: true)])
        let controller = harness.controller()

        controller.beginDrag(id: "isl-1")
        controller.drag(to: BoardPoint(x: 100, y: 100))
        controller.drag(to: BoardPoint(x: 150, y: 130))
        controller.endDrag()

        #expect(harness.writes.count == 1)
        let moved = harness.document["isl-1"]!
        #expect(moved.frame == BoardRect(x: 150, y: 130, width: 400, height: 300))
        #expect(moved.island?.minimized == true)
    }

    // MARK: - Resize

    @Test("resize respects the minimum size, pivoted on the opposite corner")
    func resizeRespectsMinSize() {
        let harness = DocumentHarness(objects: [
            "isl-1": islandObject(frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
        ])
        let controller = harness.controller()

        // Drag the bottomRight handle almost onto the origin — far past the
        // minimum in both dimensions.
        controller.beginResize(id: "isl-1", corner: .bottomRight)
        controller.resize(to: BoardPoint(x: 10, y: 10))
        #expect(controller.overlayFrame(for: "isl-1") == BoardRect(
            x: 0, y: 0, width: IslandFrameController.minWidth, height: IslandFrameController.minHeight
        ))
        controller.endResize()

        let resized = harness.document["isl-1"]!
        #expect(resized.frame.width == IslandFrameController.minWidth)
        #expect(resized.frame.height == IslandFrameController.minHeight)
        // bottomRight's pivot is the top-left corner — it must not have moved.
        #expect(resized.frame.origin == BoardPoint(x: 0, y: 0))
    }

    @Test("resize from the topLeft handle clamps to the minimum while keeping the bottomRight pivot fixed")
    func resizeTopLeftClampsAndPivots() {
        let harness = DocumentHarness(objects: [
            "isl-1": islandObject(frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
        ])
        let controller = harness.controller()

        // Drag the topLeft handle almost onto the bottomRight corner
        // (400,300) — again far past the minimum.
        controller.beginResize(id: "isl-1", corner: .topLeft)
        controller.resize(to: BoardPoint(x: 390, y: 290))
        controller.endResize()

        let resized = harness.document["isl-1"]!
        #expect(resized.frame.width == IslandFrameController.minWidth)
        #expect(resized.frame.height == IslandFrameController.minHeight)
        // topLeft's pivot is the bottom-right corner (400,300) — it must
        // still be there, which means the new origin sits minWidth/minHeight
        // back from it.
        #expect(resized.frame.maxX == 400)
        #expect(resized.frame.maxY == 300)
    }

    @Test("an ordinary resize (above the minimum) lands exactly where the pointer put it")
    func ordinaryResizeIsExact() {
        let harness = DocumentHarness(objects: [
            "isl-1": islandObject(frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
        ])
        let controller = harness.controller()

        controller.beginResize(id: "isl-1", corner: .bottomRight)
        controller.resize(to: BoardPoint(x: 500, y: 450))
        controller.endResize()

        let resized = harness.document["isl-1"]!
        #expect(resized.frame == BoardRect(x: 0, y: 0, width: 500, height: 450))
    }

    // MARK: - Per-type minimum size (VOI-87 W2)

    @Test("a talk island (minSizeProvider answering 120×44) resizes down to that minimum, not the global 240×160")
    func talkIslandResizesDownToItsOwnMinimum() {
        let harness = DocumentHarness(objects: [
            "island-talk": islandObject(id: "island-talk", frame: BoardRect(x: 0, y: 0, width: 180, height: 72)),
        ])
        let controller = harness.controller()
        controller.minSizeProvider = { id in
            id == "island-talk" ? BoardSize(width: 120, height: 44) : BoardSize(width: IslandFrameController.minWidth, height: IslandFrameController.minHeight)
        }

        // Drag the bottomRight handle almost onto the origin — far past
        // either minimum.
        controller.beginResize(id: "island-talk", corner: .bottomRight)
        controller.resize(to: BoardPoint(x: 5, y: 5))
        #expect(controller.overlayFrame(for: "island-talk") == BoardRect(x: 0, y: 0, width: 120, height: 44))
        controller.endResize()

        let resized = harness.document["island-talk"]!
        #expect(resized.frame.width == 120)
        #expect(resized.frame.height == 44)
    }

    @Test("an excalidraw island still clamps at the global 240×160 when minSizeProvider defers to it")
    func excalidrawStillClampsAtGlobalMinimum() {
        let harness = DocumentHarness(objects: [
            "island-main": islandObject(id: "island-main", frame: BoardRect(x: 0, y: 0, width: 720, height: 480)),
        ])
        let controller = harness.controller()
        controller.minSizeProvider = { id in
            id == "island-talk" ? BoardSize(width: 120, height: 44) : BoardSize(width: IslandFrameController.minWidth, height: IslandFrameController.minHeight)
        }

        controller.beginResize(id: "island-main", corner: .bottomRight)
        controller.resize(to: BoardPoint(x: 5, y: 5))
        controller.endResize()

        let resized = harness.document["island-main"]!
        #expect(resized.frame.width == IslandFrameController.minWidth)
        #expect(resized.frame.height == IslandFrameController.minHeight)
    }

    @Test("with no minSizeProvider assigned, resize clamps at the global minimum — default behavior is unchanged")
    func defaultMinSizeProviderIsGlobalMinimum() {
        let harness = DocumentHarness(objects: [
            "isl-1": islandObject(frame: BoardRect(x: 0, y: 0, width: 400, height: 300)),
        ])
        let controller = harness.controller()

        controller.beginResize(id: "isl-1", corner: .bottomRight)
        controller.resize(to: BoardPoint(x: 5, y: 5))
        controller.endResize()

        let resized = harness.document["isl-1"]!
        #expect(resized.frame.width == IslandFrameController.minWidth)
        #expect(resized.frame.height == IslandFrameController.minHeight)
    }

    // MARK: - Minimize

    @Test("toggleMinimized flips the payload in exactly one write")
    func minimizeTogglesPayload() {
        let harness = DocumentHarness(objects: ["isl-1": islandObject(minimized: false, revision: 5)])
        let controller = harness.controller()

        controller.toggleMinimized(id: "isl-1")

        #expect(harness.writes.count == 1)
        #expect(harness.writes[0].author == .user)
        #expect(harness.writes[0].baseRevision == 5)
        let toggled = harness.document["isl-1"]!
        #expect(toggled.island?.minimized == true)
        #expect(toggled.author == .user)
        #expect(toggled.revision == 6)

        controller.toggleMinimized(id: "isl-1")
        #expect(harness.document["isl-1"]!.island?.minimized == false)
    }

    @Test("toggleMinimized on a non-island object, or a missing id, is a no-op")
    func minimizeNoOpsOnNonIsland() {
        let node = CanvasObject(id: "n-1", kind: .node, frame: .zero, author: .model)
        let harness = DocumentHarness(objects: ["n-1": node])
        let controller = harness.controller()

        controller.toggleMinimized(id: "n-1")
        controller.toggleMinimized(id: "does-not-exist")

        #expect(harness.writes.isEmpty)
    }

    // MARK: - Stale rebase

    @Test("a stale drag write rebases onto the object a conflicting write left behind, and reapplies its own delta")
    func staleDragRebasesAndReapplies() {
        let harness = DocumentHarness(objects: [
            "isl-1": islandObject(frame: BoardRect(x: 100, y: 100, width: 400, height: 300), revision: 0, label: "before"),
        ])
        let controller = harness.controller()

        controller.beginDrag(id: "isl-1")
        controller.drag(to: BoardPoint(x: 100, y: 100))
        controller.drag(to: BoardPoint(x: 140, y: 160))   // +40, +60 delta

        // A conflicting write lands mid-gesture — something else (the
        // model) relabels the island. This bumps the document's revision
        // out from under the drag's `baseRevision`, and changes a field
        // (`label`) the drag itself never touched.
        let conflict = CanvasWrite(
            op: .update(islandObject(frame: BoardRect(x: 100, y: 100, width: 400, height: 300), revision: 0, label: "renamed by model")),
            baseRevision: 0, author: .model
        )
        guard case .applied = harness.document.apply(conflict) else {
            Issue.record("setup: conflicting write should have applied cleanly"); return
        }
        #expect(harness.document["isl-1"]!.revision == 1)

        controller.endDrag()

        // Two attempts: the first lands baseRevision 0 against a document
        // now at revision 1 (stale); the second rebases onto the winner.
        #expect(harness.writes.count == 2)
        #expect(harness.writes[0].baseRevision == 0)
        #expect(harness.writes[1].baseRevision == 1)
        #expect(harness.writes[1].author == .user)

        let final = harness.document["isl-1"]!
        // The gesture's own shape (+40, +60) survived, reapplied on top of
        // the frame the conflicting write left — not the frame the drag
        // itself started from (they happen to be the same frame here, but
        // the label proves which write this landed on top of).
        #expect(final.frame == BoardRect(x: 140, y: 160, width: 400, height: 300))
        #expect(final.label == "renamed by model")
        #expect(final.author == .user)
        #expect(final.revision == 2)
    }

    @Test("a stale minimize rebases by flipping whatever the winning write left the payload as")
    func staleMinimizeRebases() {
        let harness = DocumentHarness(objects: [
            "isl-1": islandObject(minimized: false, revision: 0, label: "before"),
        ])
        let controller = harness.controller()

        // `toggleMinimized` reads fresh immediately before its first write,
        // so the only place a real race can land is between that read and
        // the write reaching the document — `injectBeforeNextWrite` puts
        // the conflict exactly there: something else (the model) relabels
        // the island, bumping its revision out from under the toggle's
        // `baseRevision` right as the toggle's own write is about to land.
        let conflict = CanvasWrite(
            op: .update(islandObject(minimized: false, revision: 0, label: "renamed by model")),
            baseRevision: 0, author: .model
        )
        harness.injectBeforeNextWrite = {
            guard case .applied = harness.document.apply(conflict) else {
                Issue.record("setup: conflicting write should have applied cleanly"); return
            }
        }

        controller.toggleMinimized(id: "isl-1")

        // Two attempts: the first carries baseRevision 0 into a document the
        // injected conflict just moved to revision 1 (stale); the second
        // rebases onto the winner and flips ITS value.
        #expect(harness.writes.count == 2)
        #expect(harness.writes[0].baseRevision == 0)
        #expect(harness.writes[1].baseRevision == 1)
        #expect(harness.writes[1].author == .user)

        let toggled = harness.document["isl-1"]!
        #expect(toggled.island?.minimized == true)
        #expect(toggled.label == "renamed by model")
        #expect(toggled.author == .user)
        #expect(toggled.revision == 2)
    }
}
