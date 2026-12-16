import Foundation
import Testing
@testable import Base
@testable import Whiteboard

/// `DrawValidator` checks a diagram before it is drawn (round 1 spec, "Draw
/// validation"). Its errors go back to the model for one fix-up.
struct DrawValidatorTests {

    private static func node(_ id: String, _ kind: DiagramNode.Kind = .action,
                             label: String? = nil, parent: String? = nil, source: String? = "log") -> DiagramNode {
        DiagramNode(id: id, label: label ?? id, kind: kind, parent: parent, source: source)
    }

    private static func edge(_ from: String, _ to: String, _ condition: String? = nil) -> DiagramEdge {
        DiagramEdge(from: from, to: to, condition: condition)
    }

    /// v57 turn 8: two notes used as edge endpoints, and `reply` drawn with
    /// nothing connected to it.
    private static let v57Nodes: [DiagramNode] = [
        node("imgnote", .note), node("paste"), node("reply"), node("talkoff", .note),
        node("classify", .decision), node("image"), node("textlink"), node("refused", .end),
        node("talkon"), node("conversation"), node("confirm"), node("work", .end),
    ]

    @Test("v57 turn 8: notes used as edge endpoints and the orphan are errors")
    func v57TurnEight() {
        let diagram = Diagram(nodes: Self.v57Nodes, edges: [
            Self.edge("imgnote", "image"), Self.edge("talkoff", "textlink"),
            Self.edge("paste", "classify"),
            Self.edge("classify", "image", "image"), Self.edge("classify", "refused", "other"),
            Self.edge("classify", "textlink", "text or link"),
            Self.edge("textlink", "talkon"), Self.edge("talkon", "conversation"),
            Self.edge("conversation", "confirm"), Self.edge("confirm", "work"),
        ])
        let result = DrawValidator.validate(diagram)
        #expect(result.errors.contains { $0.contains("imgnote") && $0.contains("note") })
        #expect(result.errors.contains { $0.contains("talkoff") && $0.contains("note") })
        #expect(result.errors.contains { $0.contains("reply") && $0.contains("no edge") })
        #expect(result.errors.count == 3, "got \(result.errors)")
        #expect(!result.isValid)
    }

    @Test("v57 turn 8, corrected: notes attached to nodes and reply connected passes")
    func v57TurnEightCorrected() {
        var nodes = Self.v57Nodes
        nodes[0] = Self.node("imgnote", .note, parent: "image")
        nodes[3] = Self.node("talkoff", .note, parent: "textlink")
        let diagram = Diagram(nodes: nodes, edges: [
            Self.edge("paste", "classify"),
            Self.edge("classify", "image", "image"), Self.edge("classify", "refused", "other"),
            Self.edge("classify", "textlink", "text or link"),
            Self.edge("image", "reply"),
            Self.edge("textlink", "talkon"), Self.edge("talkon", "conversation"),
            Self.edge("conversation", "confirm"), Self.edge("confirm", "work"),
        ])
        let result = DrawValidator.validate(diagram)
        #expect(result.errors == [])
        #expect(result.isValid)
    }

    @Test("decision rules, label length, unknown ids")
    func otherRules() {
        let long = String(repeating: "x", count: 61)
        let diagram = Diagram(nodes: [
            Self.node("a", .decision), Self.node("b"), Self.node("c"),
            Self.node("d", .decision), Self.node("e", label: long),
        ], edges: [
            Self.edge("a", "b", "yes"), Self.edge("a", "c", "Yes"),
            Self.edge("d", "e", "ok"), Self.edge("b", "ghost"),
        ])
        let errors = DrawValidator.validate(diagram).errors
        #expect(errors.contains { $0.contains("\"a\"") && $0.contains("same condition") }, "got \(errors)")
        #expect(errors.contains { $0.contains("\"d\"") && $0.contains("2 outgoing") }, "got \(errors)")
        #expect(errors.contains { $0.contains("\"e\"") && $0.contains("60") }, "got \(errors)")
        #expect(errors.contains { $0.contains("ghost") && $0.contains("unknown") }, "got \(errors)")
    }

    @Test("a missing source is not an error; the node is listed as unverified")
    func unverifiedSources() {
        let diagram = Diagram(nodes: [Self.node("a", source: nil), Self.node("b")],
                              edges: [Self.edge("a", "b")])
        let result = DrawValidator.validate(diagram)
        #expect(result.isValid)
        #expect(result.unverified == ["a"])
    }

    @Test("today's draw operations: a note used in connect is an error, a known board id is not unknown")
    func drawOperationAdapter() {
        let ops = [
            DrawOperation(op: DrawOperation.createNode, id: "n1", label: "Paste"),
            DrawOperation(op: DrawOperation.createNode, id: "n2", label: "Why", kind: "note"),
            DrawOperation(op: DrawOperation.connect, from: "n2", to: "n1"),
            DrawOperation(op: DrawOperation.connect, from: "n1", to: "old"),
            DrawOperation(op: DrawOperation.annotate, id: "missing", text: "hm"),
        ]
        let errors = DrawValidator.validate(operations: ops, existingIDs: ["old"]).errors
        #expect(errors.contains { $0.contains("n2") && $0.contains("note") }, "got \(errors)")
        #expect(errors.contains { $0.contains("missing") && $0.contains("unknown") }, "got \(errors)")
        #expect(!errors.contains { $0.contains("\"old\"") }, "got \(errors)")
        #expect(errors.count == 2, "got \(errors)")
    }
}
