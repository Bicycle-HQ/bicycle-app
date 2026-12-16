import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Whiteboard

/// A flowchart with a loop (board 4798A77A, insertion sort drawn as
/// compare → fits → insert → choice → compare, and fits → shift → compare),
/// drawn fresh in one batch by this build. Three things went wrong:
///
/// - every node in the cycle ranked 0, so the labelled gaps under "compare"
///   came out at `vGap`, 80, not the 107 a label needs;
/// - the unlabelled return arrows choice → compare and shift → compare took
///   the between-rows lane just under compare and ran straight through
///   "no cards left";
/// - Excalidraw curved those four-point arrows (roundness type 2) into a hook
///   at their short last segment.
@Suite("Loop board — room for labels, arrows around them, sharp bends")
struct LoopBoardTests {
    /// The board's nodes, note and edges as journaled, in the order they
    /// were created (the order the model drew them, which is the order the
    /// layout's back-edge search follows), with the shapes' frames zeroed,
    /// which is how `DrawPlanner` hands fresh objects to the layout.
    static func objects() -> [CanvasObject] {
        let json = """
        [
        {"author":"model","height":0,"id":"d0e3b_ins_start","kind":"node","label":"Start with hand","revision":0,"style":{"marker":"unverified"},"width":0,"x":0,"y":0},
        {"author":"model","height":0,"id":"d0e3b_ins_choice","kind":"node","label":"Take next card","revision":0,"style":{"marker":"unverified"},"width":0,"x":0,"y":0},
        {"author":"model","height":0,"id":"d0e3b_ins_compare","kind":"node","label":"Compare with sorted side","revision":0,"style":{"marker":"unverified","shape":"diamond"},"width":0,"x":0,"y":0},
        {"author":"model","height":0,"id":"d0e3b_ins_fits","kind":"node","label":"Fits here?","revision":0,"style":{"marker":"unverified","shape":"diamond"},"width":0,"x":0,"y":0},
        {"author":"model","height":0,"id":"d0e3b_ins_shift","kind":"node","label":"Shift bigger card right","revision":0,"style":{},"width":0,"x":0,"y":0},
        {"author":"model","height":0,"id":"d0e3b_ins_insert","kind":"node","label":"Insert card","revision":0,"style":{"marker":"unverified"},"width":0,"x":0,"y":0},
        {"author":"model","height":0,"id":"d0e3b_ins_done","kind":"node","label":"All cards sorted","revision":0,"style":{"marker":"unverified"},"width":0,"x":0,"y":0},
        {"author":"model","height":0,"id":"note:d0e3b_ins_shift:2tqpti5ugfg58","kind":"note","label":"Slide each bigger card right until it fits.","parentID":"d0e3b_ins_shift","revision":0,"style":{},"width":0,"x":0,"y":0},
        {"author":"model","from":"d0e3b_ins_start","height":0,"id":"edge:d0e3b_ins_start->d0e3b_ins_choice","kind":"edge","revision":0,"style":{},"to":"d0e3b_ins_choice","width":0,"x":0,"y":0},
        {"author":"model","from":"d0e3b_ins_choice","height":0,"id":"edge:d0e3b_ins_choice->d0e3b_ins_compare","kind":"edge","revision":0,"style":{},"to":"d0e3b_ins_compare","width":0,"x":0,"y":0},
        {"author":"model","edgeLabel":"next card","from":"d0e3b_ins_compare","height":0,"id":"edge:d0e3b_ins_compare->d0e3b_ins_fits","kind":"edge","revision":0,"style":{},"to":"d0e3b_ins_fits","width":0,"x":0,"y":0},
        {"author":"model","edgeLabel":"no cards left","from":"d0e3b_ins_compare","height":0,"id":"edge:d0e3b_ins_compare->d0e3b_ins_done","kind":"edge","revision":0,"style":{},"to":"d0e3b_ins_done","width":0,"x":0,"y":0},
        {"author":"model","edgeLabel":"no","from":"d0e3b_ins_fits","height":0,"id":"edge:d0e3b_ins_fits->d0e3b_ins_shift","kind":"edge","revision":0,"style":{},"to":"d0e3b_ins_shift","width":0,"x":0,"y":0},
        {"author":"model","edgeLabel":"yes","from":"d0e3b_ins_fits","height":0,"id":"edge:d0e3b_ins_fits->d0e3b_ins_insert","kind":"edge","revision":0,"style":{},"to":"d0e3b_ins_insert","width":0,"x":0,"y":0},
        {"author":"model","from":"d0e3b_ins_shift","height":0,"id":"edge:d0e3b_ins_shift->d0e3b_ins_compare","kind":"edge","revision":0,"style":{},"to":"d0e3b_ins_compare","width":0,"x":0,"y":0},
        {"author":"model","from":"d0e3b_ins_insert","height":0,"id":"edge:d0e3b_ins_insert->d0e3b_ins_choice","kind":"edge","revision":0,"style":{},"to":"d0e3b_ins_choice","width":0,"x":0,"y":0}
        ]
        """
        return try! JSONDecoder().decode([CanvasObject].self, from: Data(json.utf8))
    }

    static func laidOut() -> [CanvasObject] { EdgeLabelPlacementTests.laidOut(objects()) }

    static func id(_ name: String) -> String { "d0e3b_ins_" + name }

    /// Whether every point of `path` is within 0.5pt of the line through its
    /// ends. Written here, not shared with render, so the test checks render.
    static func collinear(_ path: [BoardPoint]) -> Bool {
        guard let a = path.first, let b = path.last else { return true }
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 0 else { return true }
        return path.allSatisfy { p in abs((b.x - a.x) * (a.y - p.y) - (a.x - p.x) * (b.y - a.y)) / length <= 0.5 }
    }

    @Test("every labelled edge's row gap holds its label, in the loop too")
    func labelledGaps() throws {
        let objects = Self.laidOut()
        let frames = Dictionary(uniqueKeysWithValues: objects.filter { $0.kind != .edge }.map { ($0.id, $0.frame) })
        for edge in objects.compactMap(\.edge) where edge.edgeLabel != nil {
            let from = try #require(frames[edge.from]), to = try #require(frames[edge.to])
            guard to.minY >= from.maxY else { continue }
            #expect(to.minY - from.maxY >= LayoutMetrics.rowGap(forEdgeLabel: edge.edgeLabel),
                    "\(edge.from) → \(edge.to): \(to.minY - from.maxY)")
        }
    }

    @Test("no arrow but its own crosses a label; every label leaves its arrow's ends; no unlabelled arrow crosses a label")
    func labelsAreClear() throws {
        let rendered = ElementMapping.render(Self.laidOut())
        if let path = ProcessInfo.processInfo.environment["WHITEBOARD_DUMP_LOOP_SCENE"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(rendered).write(to: URL(fileURLWithPath: path))
        }
        let arrows = rendered.filter { $0.type == "arrow" }
        let pairs = EdgeLabelPlacementTests.labelledArrows(rendered)
        #expect(pairs.count == 4)
        for (arrow, label) in pairs {
            let rect = EdgeLabelPlacementTests.excalidrawRect(of: label, on: arrow)
            let masked = rect.insetBy(dx: -EdgeRouter.labelMaskPadding, dy: -EdgeRouter.labelMaskPadding)
            for other in arrows where other.id != arrow.id {
                #expect(!WhiteboardV13LayoutTests.crosses(EdgeLabelPlacementTests.polyline(other), masked),
                        "\(other.id) runs through \(label.text ?? "")")
            }
            let ends = EdgeLabelPlacementTests.visibleEnds(of: EdgeLabelPlacementTests.polyline(arrow), around: rect)
            #expect(min(ends.before, ends.after) >= EdgeRouter.minVisibleEnd, "\(arrow.id): \(ends)")
        }
    }

    @Test("every arrow's first and last segments are long enough for its head")
    func endsAreLongEnough() {
        for arrow in ElementMapping.render(Self.laidOut()) where arrow.type == "arrow" {
            let path = EdgeLabelPlacementTests.polyline(arrow)
            for (a, b) in [(path[0], path[1]), (path[path.count - 2], path[path.count - 1])] {
                #expect(hypot(b.x - a.x, b.y - a.y) >= EdgeRouter.minVisibleEnd - 0.001, "\(arrow.id): \(path)")
            }
        }
    }

    @Test("an arrow that turns a corner is drawn sharp; a straight one keeps its roundness")
    func bendsAreSharp() {
        var bent = 0
        for arrow in ElementMapping.render(Self.laidOut()) where arrow.type == "arrow" {
            if Self.collinear(EdgeLabelPlacementTests.polyline(arrow)) {
                #expect(arrow.roundness == .init(type: 2), "\(arrow.id)")
            } else {
                bent += 1
                #expect(arrow.roundness == nil, "\(arrow.id): \(EdgeLabelPlacementTests.polyline(arrow))")
            }
        }
        #expect(bent > 0, "the fixture only tests anything if some arrow bends")
    }

    // MARK: Top to bottom

    static let drawnRanks = ["start": 0, "choice": 1, "compare": 2, "fits": 3, "done": 3, "insert": 4, "shift": 4]

    @Test("the loop reads top to bottom: back edges shift → compare and insert → choice, the rest ranked down from start")
    func loopRanks() {
        let objects = Self.objects()
        let edges = objects.compactMap(\.edge)
        let ids = Set(objects.filter { $0.kind == .node }.map(\.id))
        let back = LayeredLayout.backEdges(ids: ids, edges: edges).map { edges[$0].from + "->" + edges[$0].to }
        #expect(Set(back) == [Self.id("shift") + "->" + Self.id("compare"), Self.id("insert") + "->" + Self.id("choice")])
        let ranks = LayeredLayout.ranks(ids: ids, edges: edges)
        for (name, rank) in Self.drawnRanks { #expect(ranks[Self.id(name)] == rank, "\(name): \(ranks[Self.id(name)] ?? -1)") }

        let laid = Self.laidOut()
        let frames = Dictionary(uniqueKeysWithValues: laid.filter { $0.kind == .node }.map { ($0.id, $0.frame) })
        for (a, ra) in Self.drawnRanks {
            for (b, rb) in Self.drawnRanks where ra < rb {
                #expect(frames[Self.id(a)]!.maxY < frames[Self.id(b)]!.minY, "\(a) is not above \(b)")
            }
        }
        let backSet = Set(back)
        for edge in edges where !backSet.contains(edge.from + "->" + edge.to) {
            #expect(frames[edge.to]!.minY > frames[edge.from]!.maxY, "\(edge.from) → \(edge.to) does not point down")
        }
    }

    @Test("the same board laid out twice lands in the same frames")
    func deterministic() {
        #expect(Self.laidOut() == Self.laidOut())
    }

    @Test("no arrow on the loop board runs through a box or note that is not its own")
    func noArrowThroughAForeignBox() {
        let crossed = EdgeLabelPlacementTests.boxesCrossed(in: Self.laidOut())
        #expect(crossed.isEmpty, "\(crossed)")
    }

    // MARK: Units

    @Test("a source whose side stub would cross a neighbour in its row leaves from its bottom")
    func leavesFromItsBottom() throws {
        func node(_ id: String, _ x: Double, _ y: Double, _ w: Double = 180, _ h: Double = 64) -> CanvasObject {
            CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: y, width: w, height: h), label: id, author: .model)
        }
        // s is below t and to its right; n sits in s's row on its left, and
        // m right of s, so neither side stub out of s is clear. b blocks the
        // straight line and every between-rows lane across, and c blocks
        // the climb into t from any lane below b.
        let scene = [
            node("t", 80, 80), node("c", 80, 260), node("b", 300, 170, 180, 200),
            node("n", 300, 440), node("s", 520, 440), node("m", 740, 440),
            EdgeLabelPlacementTests.edge("s", "t"),
        ]
        let crossed = EdgeLabelPlacementTests.boxesCrossed(in: scene)
        #expect(crossed.isEmpty, "\(crossed)")
        let arrow = EdgeLabelPlacementTests.polyline(try #require(
            ElementMapping.render(scene).first { $0.id == DrawPlanner.edgeID(from: "s", to: "t") }))
        let s = scene.first { $0.id == "s" }!.frame
        #expect(abs(arrow[0].x - s.midX) < 0.001 && arrow[0].y > s.maxY, "leaves from s's bottom: \(arrow)")
        #expect(hypot(arrow[1].x - arrow[0].x, arrow[1].y - arrow[0].y) >= EdgeRouter.minVisibleEnd)
    }

    @Test("an unlabelled arrow whose between-rows lane would cross a placed label moves its lane and crosses no label")
    func laneMovesOffALabel() throws {
        func node(_ id: String, _ x: Double, _ y: Double, _ w: Double = 180, _ h: Double = 64) -> CanvasObject {
            CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: y, width: w, height: h), label: id, author: .model)
        }
        let scene = [
            node("x", 80, 80), node("y", 700, 357),
            // On the straight line from x to y, so x → y has to take a lane.
            node("z", 280, 160, 140, 80),
            // p → q is exactly a labelled gap apart, so its label cannot
            // slide off the lane x → y would take by default.
            node("p", 440, 200), node("q", 440, 200 + 64 + LayoutMetrics.rowGap(forEdgeLabel: "a label here")),
            EdgeLabelPlacementTests.edge("p", "q", "a label here"),
            EdgeLabelPlacementTests.edge("x", "y"),
        ]
        let rendered = ElementMapping.render(scene)
        let pair = try #require(EdgeLabelPlacementTests.labelledArrows(rendered).first)
        let label = EdgeLabelPlacementTests.excalidrawRect(of: pair.label, on: pair.arrow)
            .insetBy(dx: -EdgeRouter.labelMaskPadding, dy: -EdgeRouter.labelMaskPadding)
        let arrow = EdgeLabelPlacementTests.polyline(try #require(rendered.first { $0.id == DrawPlanner.edgeID(from: "x", to: "y") }))
        #expect(!WhiteboardV13LayoutTests.crosses(arrow, label), "\(arrow) through \(label)")
        for box in scene.filter({ $0.kind == .node && !["x", "y"].contains($0.id) }).map(\.frame) {
            #expect(!WhiteboardV13LayoutTests.crosses(arrow, box), "\(arrow) through \(box)")
        }
        #expect(hypot(arrow[1].x - arrow[0].x, arrow[1].y - arrow[0].y) >= EdgeRouter.minVisibleEnd)
        let n = arrow.count
        #expect(hypot(arrow[n - 1].x - arrow[n - 2].x, arrow[n - 1].y - arrow[n - 2].y) >= EdgeRouter.minVisibleEnd)
    }
}
