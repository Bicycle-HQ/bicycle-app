import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Whiteboard
@testable import Compose
@testable import Stage

/// Hand run v13: notes in the arrow path, "unverified" boxes, arrows through
/// boxes, edge labels on top of each other, and walk narration that dropped
/// the shape names.
@Suite("Whiteboard v13 layout")
struct WhiteboardV13LayoutTests {
    // MARK: Helpers

    static func node(_ id: String, _ label: String? = nil, kind: CanvasObject.Kind = .node,
                     parent: String? = nil, frame: BoardRect = .zero, decision: Bool = false) -> CanvasObject {
        var object = CanvasObject(id: id, kind: kind, frame: frame, label: label ?? id, author: .model,
                                  parentID: parent)
        if decision { object.style.shape = DrawPlanner.decisionShape }
        return object
    }

    static func edge(_ from: String, _ to: String, _ label: String? = nil) -> CanvasObject {
        CanvasObject(id: DrawPlanner.edgeID(from: from, to: to), kind: .edge, frame: .zero, author: .model,
                     edge: .init(from: from, to: to, edgeLabel: label))
    }

    /// Lays `objects` out with `LayeredLayout` and returns them with frames.
    static func laidOut(_ objects: [CanvasObject]) -> [CanvasObject] {
        let shapes = objects.filter { $0.kind != .edge }
        let edges = objects.compactMap(\.edge)
        let frames = LayeredLayout().place(unplaced: shapes, placed: [], edges: edges)
        return objects.map { object in
            var placed = object
            if let frame = frames[object.id] { placed.frame = frame }
            return placed
        }
    }

    /// An arrow's points, absolute.
    static func polyline(_ arrow: ElementMapping.RenderedElement) -> [BoardPoint] {
        (arrow.points ?? []).map { BoardPoint(x: arrow.x + $0[0], y: arrow.y + $0[1]) }
    }

    /// Whether any segment of `points` passes through `rect` (sampled finely).
    static func crosses(_ points: [BoardPoint], _ rect: BoardRect) -> Bool {
        let inner = rect.insetBy(dx: 2, dy: 2)
        for (a, b) in zip(points, points.dropFirst()) {
            for step in 0...400 {
                let t = Double(step) / 400
                let p = BoardPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                if inner.contains(p) { return true }
            }
        }
        return false
    }

    static func rect(_ element: ElementMapping.RenderedElement) -> BoardRect {
        BoardRect(x: element.x, y: element.y, width: element.width, height: element.height)
    }

    static func element(_ id: String, in rendered: [ElementMapping.RenderedElement]) throws -> ElementMapping.RenderedElement {
        try #require(rendered.first { $0.id == id }, "no element \(id)")
    }

    // MARK: 1. Notes beside their node

    @Test("a note sits beside its node and crosses none of the node's outgoing arrows or their labels")
    func noteBesideNode() throws {
        let objects = Self.laidOut([
            Self.node("gate", "Confirmation gate asks", decision: true),
            Self.node("send", "Send / proceed"),
            Self.node("halt", "Halt, wait for choice"),
            Self.node("n", "Gate asks permission before background work or anything risky.", kind: .note,
                      parent: "gate"),
            Self.edge("gate", "send", "approved"),
            Self.edge("gate", "halt", "not yet"),
        ])
        let gate = try #require(objects.first { $0.id == "gate" }).frame
        let note = try #require(objects.first { $0.id == "n" }).frame
        #expect(note.minX > gate.maxX, "the note is to the right of its node, got \(note) for \(gate)")

        let rendered = ElementMapping.render(objects)
        for id in [DrawPlanner.edgeID(from: "gate", to: "send"), DrawPlanner.edgeID(from: "gate", to: "halt")] {
            let arrow = try Self.element(id, in: rendered)
            #expect(!Self.crosses(Self.polyline(arrow), note), "\(id) runs through the note")
            let label = EdgeLabelPlacementTests.excalidrawRect(of: try Self.element(id + "/label", in: rendered), on: arrow)
            #expect(!label.intersects(note), "\(id)'s label sits under the note")
        }
        // Joined to its node by a thin connector.
        let connector = try Self.element("n/connector", in: rendered)
        #expect(connector.type == "line")
    }

    // MARK: 2. Unverified is a marker on the node

    @Test("a new node with no source carries a dashed marker, not an \"unverified\" note")
    @MainActor
    func unverifiedIsAMarker() throws {
        let ops = CollaborationPlan.drawOperations(
            [.createNode(id: "t", label: "Plain step", kind: .action, parent: nil, source: nil)],
            board: CollaborationBoard())
        #expect(!ops.contains { $0.op == DrawOperation.annotate && $0.text == CollaborationPlan.unverifiedNote })
        #expect(ops.contains { $0.op == DrawOperation.restyle && $0.id == "t" && $0.style == DrawPlanner.unverifiedMarker })

        let plan = DrawPlanner.plan(ops, in: CanvasDocument(), layout: LayeredLayout())
        #expect(plan.skipped.isEmpty, "\(plan.skipped)")
        let created = plan.writes.compactMap { write -> CanvasObject? in
            if case let .create(object) = write.op { return object }
            return nil
        }
        #expect(!created.contains { $0.kind == .note }, "no note is drawn")
        let node = try #require(created.first { $0.id == "t" })
        #expect(node.style.marker == DrawPlanner.unverifiedMarker)

        let rendered = ElementMapping.render(created)
        #expect(!rendered.contains { $0.text == CollaborationPlan.unverifiedNote })
        #expect(try Self.element("t", in: rendered).strokeStyle == "dashed")
    }

    // MARK: 3. A skip edge goes around

    @Test("an edge that skips nodes in the column goes around them, label included")
    func skipEdgeGoesAround() throws {
        let objects = Self.laidOut([
            Self.node("ask", "Decision needed?", decision: true),
            Self.node("route", "System One routes it"),
            Self.node("fast", "Fast routing & reply"),
            Self.node("speak", "Answer via voice"),
            Self.node("n", "Decision making splits between System One, the voice model, and the confirmation gate.",
                      kind: .note, parent: "route"),
            Self.edge("ask", "route", "has a decision"),
            Self.edge("route", "fast"),
            Self.edge("fast", "speak"),
            Self.edge("ask", "speak", "none, just answer"),
        ])
        let frames = Dictionary(uniqueKeysWithValues: objects.filter { $0.kind != .edge }.map { ($0.id, $0.frame) })
        let rendered = ElementMapping.render(objects)
        let skipID = DrawPlanner.edgeID(from: "ask", to: "speak")
        let arrow = try Self.element(skipID, in: rendered)
        let label = EdgeLabelPlacementTests.excalidrawRect(of: try Self.element(skipID + "/label", in: rendered), on: arrow)
        for id in ["route", "fast", "n"] {
            let box = try #require(frames[id])
            #expect(!Self.crosses(Self.polyline(arrow), box), "the skip edge runs through \(id)")
            #expect(!label.intersects(box), "the skip edge's label sits on \(id)")
        }
    }

    // MARK: 4. Labels from one node do not overlap

    @Test("two labels leaving one diamond do not overlap, laid out or hand placed")
    func labelsFromOneDiamondDoNotOverlap() throws {
        let laid = Self.laidOut([
            Self.node("risk", "Risky or background?", decision: true),
            Self.node("speak", "Answer via voice"),
            Self.node("gate", "Confirmation gate asks", decision: true),
            Self.edge("risk", "speak", "safe"),
            Self.edge("risk", "gate", "risky / background"),
        ])
        // Hand placed so the straight-line midpoints put the two labels on
        // top of each other.
        let placed = [
            Self.node("risk", frame: BoardRect(x: 300, y: 80, width: 180, height: 64), decision: true),
            Self.node("speak", frame: BoardRect(x: 80, y: 260, width: 180, height: 64)),
            Self.node("gate", frame: BoardRect(x: 520, y: 260, width: 180, height: 64)),
            Self.edge("risk", "speak", "safe, answer right away"),
            Self.edge("risk", "gate", "risky / background"),
        ]
        // Read each label where Excalidraw draws it — from its arrow's
        // points, by `boundLabelCenter` — not from the x/y render stored:
        // Excalidraw ignores a bound arrow label's x/y, which is how the
        // insertion-sort board's labels overlapped while this test passed.
        for objects in [laid, placed] {
            let rendered = ElementMapping.render(objects)
            func drawn(_ id: String) throws -> BoardRect {
                EdgeLabelPlacementTests.excalidrawRect(of: try Self.element(id + "/label", in: rendered),
                                                       on: try Self.element(id, in: rendered))
            }
            let a = try drawn(DrawPlanner.edgeID(from: "risk", to: "speak"))
            let b = try drawn(DrawPlanner.edgeID(from: "risk", to: "gate"))
            #expect(!a.intersects(b), "labels overlap: \(a) and \(b)")
        }
    }

    // MARK: 5. Walk narration names the shape

    @Test("a cue with no words after it gets the shape's label, so speech names the shape")
    func bareCueGetsLabel() throws {
        let board = CollaborationBoard(
            nodes: [DiagramNode(id: "ask", label: "Decision needed?"), DiagramNode(id: "fast", label: "Fast routing & reply"),
                    DiagramNode(id: "route", label: "System One routes it")],
            edges: [.init(id: "e1", from: "ask", to: "route"), .init(id: "e2", from: "route", to: "fast")])
        let script = WalkScript.build([
            .init(narration: "A decision enters at ⟨hl:ask⟩; then the call is made at ⟨hl:route⟩ and continues at ⟨hl:fast⟩.",
                  ops: [.restyle(id: "ask", style: .current)]),
            .init(narration: "⟨hl:route⟩ hands it on.", ops: [.restyle(id: "route", style: .current)]),
        ], drawingID: "w", after: board)
        #expect(script.steps.map(\.narration) == [
            "A decision enters at ⟨hl:ask⟩ Decision needed?; then the call is made at ⟨hl:route⟩ System One routes it "
                + "and continues at ⟨hl:fast⟩ Fast routing & reply.",
            "⟨hl:route⟩ hands it on.",
        ])
        let spoken = WalkPlayer.cues(in: script.steps[0].narration, surface: "w").text
        #expect(spoken.hasPrefix("A decision enters at Decision needed?;"))
    }

    // MARK: 6. The prompt says so too

    @Test("the collaboration prompt says a marker goes before the words that name the shape, never in place of them")
    func promptHasMarkerRule() {
        #expect(CollaborationPrompt.stepwiseRules.contains("never in place of them"))
    }
}
