import Foundation
import Testing
@testable import Base
@testable import Whiteboard

@Suite("LayeredLayout")
struct LayeredLayoutTests {
    static func node(_ id: String, frame: BoardRect = .zero, parent: String? = nil, kind: CanvasObject.Kind = .node) -> CanvasObject {
        CanvasObject(id: id, kind: kind, frame: frame, label: id, author: .model, parentID: parent)
    }
    static func edge(_ from: String, _ to: String) -> CanvasObject.EdgePayload { .init(from: from, to: to) }
    static func overlaps(_ a: BoardRect, _ b: BoardRect) -> Bool { a.intersects(b) }

    @Test("a chain lays out top-down by rank, no overlaps, deterministic")
    func chainByRank() {
        let nodes = ["a", "b", "c"].map { Self.node($0) }
        let edges = [Self.edge("a", "b"), Self.edge("b", "c")]
        let frames = LayeredLayout().place(unplaced: nodes, placed: [], edges: edges)
        #expect(frames.count == 3)
        #expect(frames["a"]!.minY < frames["b"]!.minY)
        #expect(frames["b"]!.minY < frames["c"]!.minY)
        let again = LayeredLayout().place(unplaced: nodes, placed: [], edges: edges)
        #expect(frames == again, "same input, same output")
    }

    @Test("siblings in one rank never overlap")
    func siblingsSpread() {
        let nodes = ["root", "x", "y", "z"].map { Self.node($0) }
        let edges = [Self.edge("root", "x"), Self.edge("root", "y"), Self.edge("root", "z")]
        let frames = LayeredLayout().place(unplaced: nodes, placed: [], edges: edges)
        let rects = Array(frames.values)
        for i in rects.indices { for j in rects.indices where j > i {
            #expect(!Self.overlaps(rects[i], rects[j]))
        } }
    }

    @Test("new siblings avoid each other while also avoiding a placed frame")
    func siblingsAvoidEachOtherAndAPlacedFrame() {
        // `p` occupies the origin row already; x, y, z are new siblings with
        // no edges, so they land in rank 0 — the same row as `p`.
        let p = Self.node("p", frame: BoardRect(origin: LayoutMetrics.origin, size: LayoutMetrics.nodeSize))
        let nodes = ["x", "y", "z"].map { Self.node($0) }
        let frames = LayeredLayout().place(unplaced: nodes, placed: [p], edges: [])
        #expect(frames["p"] == nil, "a placed frame is input, not output")
        var rects = Array(frames.values)
        rects.append(p.frame)
        for i in rects.indices { for j in rects.indices where j > i {
            #expect(!Self.overlaps(rects[i], rects[j]))
        } }
    }

    @Test("placed frames are never returned and never collided with")
    func placedFramesAreSacred() {
        // The user dragged `a` somewhere the layout would never choose.
        let a = Self.node("a", frame: BoardRect(x: 500, y: 500, width: 180, height: 64))
        let b = Self.node("b")
        let frames = LayeredLayout().place(unplaced: [b], placed: [a], edges: [Self.edge("a", "b")])
        #expect(frames["a"] == nil, "a placed frame is input, not output")
        let bFrame = frames["b"]!
        #expect(!Self.overlaps(bFrame, a.frame))
        #expect(bFrame.minY > a.frame.maxY, "a child lands below its placed parent")
    }

    @Test("a note sits beside its parent, to the right, top-aligned")
    func noteBelowParent() {
        let a = Self.node("a", frame: BoardRect(x: 80, y: 80, width: 180, height: 64))
        let n = Self.node("n", parent: "a", kind: .note)
        let frames = LayeredLayout().place(unplaced: [n], placed: [a], edges: [])
        let f = frames["n"]!
        #expect(f.minX >= a.frame.maxX && f.minX - a.frame.maxX <= LayoutMetrics.noteSideGap + 1)
        #expect(abs(f.minY - a.frame.minY) < 1)
        #expect(!Self.overlaps(f, a.frame))
    }

    @Test("a note sits beside its node and the next ranked row starts below the note")
    func noteBelowAnchorPushesNextRow() throws {
        let long = "The shared engine: session and board state, canvas document state, routing"
        let a = CanvasObject(id: "a", kind: .node, frame: .zero, label: "a", author: .model)
        let b = CanvasObject(id: "b", kind: .node, frame: .zero, label: "b", author: .model)
        let n = CanvasObject(id: "n", kind: .note, frame: .zero, label: long, author: .model, parentID: "a")
        let frames = LayeredLayout().place(unplaced: [a, b, n], placed: [], edges: [Self.edge("a", "b")])
        let anchor = try #require(frames["a"])
        let note = try #require(frames["n"])
        let next = try #require(frames["b"])
        #expect(note.minX >= anchor.maxX, "to the right of its node, got \(note) beside \(anchor)")
        #expect(abs(note.minY - anchor.minY) < 1, "top-aligned with its node")
        #expect(next.minY >= note.maxY, "the next row clears the note, got \(next) vs \(note)")
    }

    @Test("a long note's frame is tall and wide enough for the label render draws in it")
    func longNoteFitsItsWrappedLabel() throws {
        let long = "The shared engine: session and board state, canvas document state, routing"
        let a = Self.node("a", frame: BoardRect(x: 80, y: 80, width: 180, height: 64))
        let n = CanvasObject(id: "n", kind: .note, frame: .zero, label: long, author: .model, parentID: "a")
        let frames = LayeredLayout().place(unplaced: [n], placed: [a], edges: [])
        var note = n
        note.frame = try #require(frames["n"])
        let rendered = ElementMapping.render([a, note])
        let label = try #require(rendered.first { $0.id == "n/label" })
        #expect(label.height <= note.frame.height, "label \(label.height) tall in a \(note.frame.height) note")
        #expect(label.y >= note.frame.minY && label.y + label.height <= note.frame.maxY)
        let lines = (label.text ?? "").split(separator: "\n")
        for line in lines where line.contains(" ") {
            #expect(ElementMapping.labelWidth(String(line)) <= label.width + 0.5, "\(line) clipped")
        }
    }

    @Test("an unconnected node still gets a frame")
    func orphanIsPlaced() {
        let frames = LayeredLayout().place(unplaced: [Self.node("lonely")], placed: [], edges: [])
        #expect(frames["lonely"] != nil)
    }

    // MARK: - Height-aware placement (VOI-43: a tall wrapped label used to
    // overflow a fixed 64pt node instead of growing it)

    @Test("a node carrying a height hint gets at least that height — LayoutMetrics.nodeSize is a minimum, not a fixed size")
    func tallNodeKeepsItsHint() {
        // DrawPlanner sets frame.height to the wrapped-label height before
        // calling place(); width stays 0 (unset) since only height grows.
        let tall = Self.node("tall", frame: BoardRect(x: 0, y: 0, width: 0, height: 100))
        let frames = LayeredLayout().place(unplaced: [tall], placed: [], edges: [])
        let frame = frames["tall"]!
        #expect(frame.height == 100)
        #expect(frame.width == LayoutMetrics.nodeSize.width, "only height grows from the hint")
    }

    @Test("two stacked tall nodes do not overlap after layout")
    func stackedTallNodesDoNotOverlap() {
        let top = Self.node("top", frame: BoardRect(x: 0, y: 0, width: 0, height: 150))
        let bottom = Self.node("bottom", frame: BoardRect(x: 0, y: 0, width: 0, height: 150))
        let frames = LayeredLayout().place(unplaced: [top, bottom], placed: [],
                                           edges: [Self.edge("top", "bottom")])
        let topFrame = frames["top"]!
        let bottomFrame = frames["bottom"]!
        #expect(!Self.overlaps(topFrame, bottomFrame))
        #expect(bottomFrame.minY >= topFrame.maxY)
    }

    @Test("a node with no height hint still gets the default nodeSize height")
    func defaultHeightUnaffected() {
        let frames = LayeredLayout().place(unplaced: [Self.node("plain")], placed: [], edges: [])
        #expect(frames["plain"]!.height == LayoutMetrics.nodeSize.height)
    }

    // MARK: - Containment (VOI-44: a node whose parentID names another node
    // is laid out INSIDE it, and the parent grows to hold it)

    /// The content area of a container: the parent's frame, minus the
    /// padding on every side. Children must fit inside it.
    static func content(of container: BoardRect) -> BoardRect {
        container.insetBy(dx: LayoutMetrics.containerPadding, dy: LayoutMetrics.containerPadding)
    }

    @Test("children are laid out inside their parent, clear of its padding and label band")
    func childrenLieInsideTheirParent() throws {
        let frames = LayeredLayout().place(
            unplaced: [Self.node("p"), Self.node("c1", parent: "p"), Self.node("c2", parent: "p")],
            placed: [], edges: []
        )
        let parent = try #require(frames["p"])
        let first = try #require(frames["c1"])
        let second = try #require(frames["c2"])

        #expect(Self.content(of: parent).contains(first))
        #expect(Self.content(of: parent).contains(second))
        let bandFloor = parent.minY + LayoutMetrics.containerLabelBand + LayoutMetrics.containerPadding
        #expect(first.minY >= bandFloor, "the label band is reserved above the children")
        #expect(second.minY >= bandFloor)
        #expect(!Self.overlaps(first, second), "siblings inside one parent never overlap")
        #expect(parent.width > LayoutMetrics.nodeSize.width, "the parent grew to enclose its children")
    }

    @Test("a parent with children is not overlapped by its own siblings")
    func containerIsNotOverlappedBySiblings() throws {
        let frames = LayeredLayout().place(
            unplaced: [Self.node("p"), Self.node("c1", parent: "p"), Self.node("c2", parent: "p"), Self.node("s")],
            placed: [], edges: []
        )
        let parent = try #require(frames["p"])
        let sibling = try #require(frames["s"])
        #expect(!Self.overlaps(parent, sibling))
        #expect(!Self.overlaps(try #require(frames["c1"]), sibling))
        #expect(!Self.overlaps(try #require(frames["c2"]), sibling))
    }

    @Test("nesting two deep keeps each level inside the one above it")
    func twoLevelsOfNesting() throws {
        let frames = LayeredLayout().place(
            unplaced: [Self.node("outer"), Self.node("middle", parent: "outer"), Self.node("inner", parent: "middle")],
            placed: [], edges: []
        )
        let outer = try #require(frames["outer"])
        let middle = try #require(frames["middle"])
        let inner = try #require(frames["inner"])
        #expect(Self.content(of: outer).contains(middle))
        #expect(Self.content(of: middle).contains(inner))
    }

    @Test("edges among siblings rank them inside the parent, not outside it")
    func siblingEdgesRankInsideTheParent() throws {
        let frames = LayeredLayout().place(
            unplaced: [Self.node("p"), Self.node("c1", parent: "p"), Self.node("c2", parent: "p")],
            placed: [], edges: [Self.edge("c1", "c2")]
        )
        let parent = try #require(frames["p"])
        let first = try #require(frames["c1"])
        let second = try #require(frames["c2"])
        #expect(first.minY < second.minY, "a sibling edge stacks the two children")
        #expect(Self.content(of: parent).contains(first))
        #expect(Self.content(of: parent).contains(second))
    }

    @Test("a note still hangs off its node, beside the container rather than inside it")
    func noteBelowAContainer() throws {
        let frames = LayeredLayout().place(
            unplaced: [Self.node("p"), Self.node("c", parent: "p"), Self.node("n", parent: "p", kind: .note)],
            placed: [], edges: []
        )
        let parent = try #require(frames["p"])
        let note = try #require(frames["n"])
        #expect(note.minX >= parent.maxX)
        #expect(!Self.overlaps(note, parent))
        #expect(Self.content(of: parent).contains(try #require(frames["c"])))
    }

    @Test("a child of a node already on the canvas lands inside the frame that node already has")
    func childrenOfAPlacedParent() throws {
        let parent = Self.node("p", frame: BoardRect(x: 300, y: 300, width: 400, height: 300))
        let frames = LayeredLayout().place(unplaced: [Self.node("c", parent: "p")], placed: [parent], edges: [])
        #expect(frames["p"] == nil, "a placed frame is input, not output")
        let child = try #require(frames["c"])
        #expect(Self.content(of: parent.frame).contains(child))
    }

    @Test("a placed parent too small for its new children grows in place, anchored at its own top-left")
    func placedParentGrowsInPlace() throws {
        let parent = Self.node("p", frame: BoardRect(x: 300, y: 300, width: 180, height: 64))
        let frames = LayeredLayout().place(
            unplaced: [Self.node("c1", parent: "p"), Self.node("c2", parent: "p")],
            placed: [parent], edges: []
        )
        let grown = try #require(frames["p"], "a container that cannot hold its new children is re-laid out")
        #expect(grown.origin == parent.frame.origin, "the corner the person left it at does not move")
        #expect(grown.width > parent.frame.width)
        #expect(Self.content(of: grown).contains(try #require(frames["c1"])))
        #expect(Self.content(of: grown).contains(try #require(frames["c2"])))
    }

    @Test("a container grows when a container inside it grows")
    func growthCarriesUpTheChain() throws {
        let outer = Self.node("outer", frame: BoardRect(x: 300, y: 300, width: 228, height: 140))
        let middle = Self.node("middle", frame: BoardRect(x: 324, y: 352, width: 180, height: 64), parent: "outer")
        let frames = LayeredLayout().place(
            unplaced: [Self.node("c1", parent: "middle"), Self.node("c2", parent: "middle")],
            placed: [outer, middle], edges: []
        )
        let grownOuter = try #require(frames["outer"])
        let grownMiddle = try #require(frames["middle"])
        #expect(grownOuter.origin == outer.frame.origin)
        #expect(Self.content(of: grownOuter).contains(grownMiddle))
        #expect(Self.content(of: grownMiddle).contains(try #require(frames["c1"])))
        #expect(Self.content(of: grownMiddle).contains(try #require(frames["c2"])))
    }

    @Test("a new top-level node routes around the grown container, not the frame it used to have")
    func newNodesRouteAroundTheGrownContainer() throws {
        let parent = Self.node("p", frame: BoardRect(x: 80, y: 80, width: 180, height: 64))
        let frames = LayeredLayout().place(
            unplaced: [Self.node("c1", parent: "p"), Self.node("c2", parent: "p"), Self.node("s")],
            placed: [parent], edges: []
        )
        let grown = try #require(frames["p"])
        #expect(!Self.overlaps(grown, try #require(frames["s"])))
    }

    @Test("a parent chain that loops back on itself still gets frames")
    func cyclicParentChainIsStillPlaced() {
        let a = Self.node("a", parent: "b")
        let b = Self.node("b", parent: "a")
        let frames = LayeredLayout().place(unplaced: [a, b], placed: [], edges: [])
        #expect(frames["a"] != nil)
        #expect(frames["b"] != nil)
    }

    // MARK: Room for edge labels

    @Test("a row gap a labelled edge crosses holds the label, its mask and both visible ends; other gaps stay vGap")
    func labelledRowGap() {
        let objects = [Self.node("a"), Self.node("b"), Self.node("c")]
        var labelled = Self.edge("a", "b")
        labelled.edgeLabel = "already sorted"
        let frames = LayeredLayout().place(unplaced: objects, placed: [], edges: [labelled, Self.edge("b", "c")])
        let need = Double(ElementMapping.labelHeight) + 2 * EdgeRouter.labelMaskPadding
            + 2 * EdgeRouter.minVisibleEnd + 2 * Double(ElementMapping.bindingGap)
        #expect(LayoutMetrics.rowGap(forEdgeLabel: "already sorted") == max(LayoutMetrics.vGap, need))
        #expect(frames["b"]!.minY - frames["a"]!.maxY >= need, "\(frames["a"]!) above \(frames["b"]!)")
        #expect(frames["c"]!.minY - frames["b"]!.maxY == LayoutMetrics.vGap)
        #expect(LayoutMetrics.vGap == 80)
    }

    @Test("siblings fed by labelled edges from one parent are spaced so the labels fit between their arrows")
    func labelledSiblingsSpread() {
        let long = "this label is long enough to crowd its neighbour"
        let objects = [Self.node("p"), Self.node("x"), Self.node("y")]
        var toX = Self.edge("p", "x"), toY = Self.edge("p", "y")
        toX.edgeLabel = long
        toY.edgeLabel = "and so is this one, nearly"
        let frames = LayeredLayout().place(unplaced: objects, placed: [], edges: [toX, toY])
        let spacing = abs(frames["y"]!.midX - frames["x"]!.midX)
        #expect(spacing >= LayoutMetrics.siblingSpacing(long, "and so is this one, nearly"), "\(spacing)")
        #expect(LayoutMetrics.siblingSpacing(long, "and so is this one, nearly")
                == Double(ElementMapping.labelWidth(long) + ElementMapping.labelWidth("and so is this one, nearly"))
                    + 2 * EdgeRouter.labelRowSeparation)
        // Unlabelled siblings keep the plain gap.
        let plain = LayeredLayout().place(unplaced: objects, placed: [], edges: [Self.edge("p", "x"), Self.edge("p", "y")])
        #expect(abs(plain["y"]!.minX - plain["x"]!.maxX) == LayoutMetrics.hGap)
    }

    @Test("an edge's label is looked up by its own two ends, not by a joined id another pair can spell too")
    func labelsKeyedByPair() {
        // a → "b->c" and "a->b" → c both join to "a->b->c".
        var labelled = Self.edge("a", "b->c")
        labelled.edgeLabel = "already sorted"
        let frames = LayeredLayout().place(
            unplaced: [Self.node("a"), Self.node("b->c"), Self.node("x"), Self.node("a->b"), Self.node("c")],
            placed: [], edges: [labelled, Self.edge("x", "a->b"), Self.edge("a->b", "c")])
        #expect(frames["c"]!.minY - frames["a->b"]!.maxY == LayoutMetrics.vGap)
    }

    @Test("a cycle with a labelled edge still gets the labelled gap, though every node in it ranks the same")
    func cycleKeepsTheLabelledGap() {
        var labelled = Self.edge("a", "b")
        labelled.edgeLabel = "next card"
        let frames = LayeredLayout().place(unplaced: [Self.node("a"), Self.node("b"), Self.node("c")], placed: [],
                                           edges: [labelled, Self.edge("b", "c"), Self.edge("c", "a")])
        let a = frames["a"]!, b = frames["b"]!
        #expect(b.minY - a.maxY >= LayoutMetrics.rowGap(forEdgeLabel: "next card"), "\(a) above \(b)")
    }

    @Test("a cycle entered from outside is laid downward from the entry; the edge closing it is the back edge")
    func cycleWithEntry() {
        let edges = [Self.edge("e", "a"), Self.edge("a", "b"), Self.edge("b", "c"), Self.edge("c", "a")]
        let ids: Set<String> = ["e", "a", "b", "c"]
        #expect(LayeredLayout.backEdges(ids: ids, edges: edges) == [3])
        #expect(LayeredLayout.ranks(ids: ids, edges: edges) == ["e": 0, "a": 1, "b": 2, "c": 3])
        let frames = LayeredLayout().place(unplaced: ["e", "a", "b", "c"].map { Self.node($0) }, placed: [], edges: edges)
        #expect(frames["e"]!.maxY < frames["a"]!.minY && frames["a"]!.maxY < frames["b"]!.minY
                && frames["b"]!.maxY < frames["c"]!.minY, "\(frames)")
        #expect(frames == LayeredLayout().place(unplaced: ["e", "a", "b", "c"].map { Self.node($0) }, placed: [], edges: edges))
    }

    @Test("an acyclic graph has no back edges")
    func acyclicHasNoBackEdges() {
        let edges = [Self.edge("a", "b"), Self.edge("a", "c"), Self.edge("b", "d"), Self.edge("c", "d"), Self.edge("a", "a")]
        #expect(LayeredLayout.backEdges(ids: ["a", "b", "c", "d"], edges: edges).isEmpty)
    }
}
