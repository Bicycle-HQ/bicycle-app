import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Whiteboard

/// Three-line labels filled their rectangles top to bottom, and a question
/// crossed the dashed diamond's outline: only the height of a rectangle hint
/// ever followed the wrap, and a diamond was drawn at the same 180×64 box as
/// a rectangle though only its middle holds text. Shapes are now sized from
/// the wrapped label, by `labelWidth`, and a diamond by Excalidraw's own rule
/// for text in a diamond, so a person touching the shape changes nothing
/// (src/edge-labels.test.mjs runs the real library against these scenes).
@Suite("Shapes fit their wrapped text")
struct ShapeFitTests {
    /// Labels that wrap to 1, 2, 3 and 4 lines in a rectangle, and one long
    /// single word.
    static let labels = [
        "Auth",
        "Wired by the voice factory",
        "Wired by the voice pipeline factory",
        "Wired by the voice pipeline factory in the app",
        "VoicePipelineFactoryCoordinatorRegistry",
    ]

    static func shape(_ id: String, _ label: String, diamond: Bool = false) -> CanvasObject {
        var object = CanvasObject(id: id, kind: .node, frame: .zero, label: label, author: .model)
        if diamond { object.style.shape = DrawPlanner.decisionShape }
        return object
    }

    /// A rectangle and a diamond for each label, laid out.
    static func fitScene() -> [CanvasObject] {
        EdgeLabelPlacementTests.laidOut(labels.enumerated().flatMap { index, label in
            [shape("r\(index)", label), shape("d\(index)", label, diamond: true)]
        })
    }

    /// A container, whose label Excalidraw pins to the top of the box.
    static func containerScene() -> [CanvasObject] {
        let box = CanvasObject(id: "box", kind: .node, frame: .zero, label: "The shared engine", author: .model)
        let child = CanvasObject(id: "inner", kind: .node, frame: .zero, label: "Inside", author: .model, parentID: "box")
        return EdgeLabelPlacementTests.laidOut([box, child])
    }

    /// Each rendered line's box, top to bottom, centred the way the label is.
    static func lineBoxes(_ label: ElementMapping.RenderedElement) -> [BoardRect] {
        let midX = label.x + label.width / 2
        return (label.text ?? "").split(separator: "\n").enumerated().map { index, line in
            let width = ElementMapping.labelWidth(String(line))
            return BoardRect(x: midX - width / 2, y: label.y + Double(index) * ElementMapping.labelHeight,
                          width: width, height: ElementMapping.labelHeight)
        }
    }

    /// How far `point` lies inside the rhombus inscribed in `frame`,
    /// perpendicular to its nearest edge; negative when outside.
    static func depth(of point: BoardPoint, inRhombusOf frame: BoardRect) -> Double {
        let a = frame.width / 2, b = frame.height / 2
        let along = abs(point.x - frame.midX) / a + abs(point.y - frame.midY) / b
        return (1 - along) * (a * b) / hypot(a, b)
    }

    static func rendered(_ id: String, in scene: [CanvasObject]) throws
        -> (frame: BoardRect, label: ElementMapping.RenderedElement) {
        let frame = try #require(scene.first { $0.id == id }).frame
        let label = try #require(ElementMapping.render(scene).first { $0.id == id + "/label" })
        return (frame, label)
    }

    @Test("the fit scene really wraps to 1, 2, 3 and 4 lines in a rectangle")
    func fixtureWraps() throws {
        let scene = Self.fitScene()
        for (index, lines) in [1, 2, 3, 4].enumerated() {
            #expect(try Self.lineBoxes(Self.rendered("r\(index)", in: scene).label).count == lines)
        }
        #expect(try Self.lineBoxes(Self.rendered("d0", in: scene).label).count == 1)
    }

    @Test("a one-line label keeps today's rectangle")
    func oneLineKeepsItsSize() {
        #expect(LayoutMetrics.fittedSize(for: Self.shape("a", "Auth")) == LayoutMetrics.nodeSize)
    }

    @Test("every line of a rectangle's label lies inside it, with padding above and below",
          arguments: 0..<5)
    func rectangleFits(index: Int) throws {
        let (frame, label) = try Self.rendered("r\(index)", in: Self.fitScene())
        for box in Self.lineBoxes(label) {
            #expect(frame.contains(box), "\(box) outside \(frame)")
            #expect(box.minX - frame.minX >= ElementMapping.boundTextPadding, "\(box) in \(frame)")
        }
        #expect(label.y - frame.minY >= ElementMapping.boundTextPadding)
        #expect(frame.maxY - (label.y + label.height) >= ElementMapping.boundTextPadding)
    }

    @Test("every line of a diamond's label lies inside the rhombus, at least the bound-text padding from its outline",
          arguments: 0..<5)
    func diamondFits(index: Int) throws {
        let (frame, label) = try Self.rendered("d\(index)", in: Self.fitScene())
        for box in Self.lineBoxes(label) {
            for corner in [BoardPoint(x: box.minX, y: box.minY), BoardPoint(x: box.maxX, y: box.minY),
                           BoardPoint(x: box.minX, y: box.maxY), BoardPoint(x: box.maxX, y: box.maxY)] {
                #expect(Self.depth(of: corner, inRhombusOf: frame) >= ElementMapping.boundTextPadding - 0.001,
                        "\(corner) of \(box) in \(frame)")
            }
        }
        // And by Excalidraw's own rule, which a redraw would otherwise apply.
        #expect(label.width <= ElementMapping.diamondTextWidth(in: frame.width))
        #expect(label.height <= ElementMapping.diamondTextHeight(in: frame.height))
    }

    @Test("a long single word widens its shape instead of spilling out")
    func longWordWidens() throws {
        let scene = Self.fitScene()
        let word = ElementMapping.labelWidth(Self.labels[4])
        #expect(word > ElementMapping.labelMaxLineWidth, "the fixture only tests anything if the word is over budget")
        #expect(try Self.rendered("r4", in: scene).frame.width >= word + 2 * ElementMapping.labelInset)
        #expect(try Self.rendered("r4", in: scene).label.width == word)
    }

    // MARK: Layout

    @Test("taller shapes do not overlap the row below, and keep the row gap")
    func tallShapesKeepTheirRows() {
        for diamond in [false, true] {
            let objects = [
                Self.shape("top", Self.labels[3], diamond: diamond),
                Self.shape("mid", Self.labels[3], diamond: diamond),
                Self.shape("low", "Auth"),
            ]
            let edges = [CanvasObject.EdgePayload(from: "top", to: "mid"), CanvasObject.EdgePayload(from: "mid", to: "low")]
            let frames = LayeredLayout().place(unplaced: objects, placed: [], edges: edges)
            let top = frames["top"]!, mid = frames["mid"]!, low = frames["low"]!
            #expect(top.height > LayoutMetrics.nodeSize.height)
            #expect(mid.minY - top.maxY >= LayoutMetrics.vGap, "\(top) above \(mid)")
            #expect(low.minY - mid.maxY >= LayoutMetrics.vGap, "\(mid) above \(low)")
        }
    }

    @Test("wide diamonds side by side in a row do not overlap")
    func wideDiamondsShareARow() {
        let objects = [Self.shape("a", "Root"), Self.shape("b", Self.labels[2], diamond: true),
                       Self.shape("c", Self.labels[3], diamond: true)]
        let edges = [CanvasObject.EdgePayload(from: "a", to: "b"), CanvasObject.EdgePayload(from: "a", to: "c")]
        let frames = LayeredLayout().place(unplaced: objects, placed: [], edges: edges)
        #expect(!frames["b"]!.intersects(frames["c"]!))
    }

    @Test("a frame already on the canvas is input: layout never resizes it for its label")
    func placedFrameIsInput() {
        let placed = CanvasObject(id: "p", kind: .node, frame: BoardRect(x: 80, y: 80, width: 120, height: 40),
                                  label: Self.labels[3], author: .user)
        let frames = LayeredLayout().place(unplaced: [Self.shape("n", "New")], placed: [placed], edges: [])
        #expect(frames["p"] == nil)
    }

    @Test("a hand-sized diamond wraps to the width it has, and is not resized by render")
    func handSizedDiamondKeepsItsFrame() throws {
        var diamond = Self.shape("d", "Risky or background work", diamond: true)
        diamond.frame = BoardRect(x: 100, y: 100, width: 200, height: 120)
        let rendered = ElementMapping.render([diamond])
        #expect(try #require(rendered.first { $0.id == "d" }).width == 200)
        let label = try #require(rendered.first { $0.id == "d/label" })
        #expect(label.width <= ElementMapping.diamondTextWidth(in: 200))
    }

    @Test("relabelling grows a shape the model drew, keeping its top-left; a shape the person drew keeps its size")
    func relabelGrows() throws {
        for (id, author, grows) in [("n", CanvasObject.Author.model, true),
                                    (ElementMapping.mintedID(for: "n"), .user, false)] {
            let frame = BoardRect(x: 300, y: 200, width: 180, height: 64)
            let object = CanvasObject(id: id, kind: .node, frame: frame, label: "Auth", author: author)
            let doc = DrawPlannerTests.doc([object])
            let ops = [DrawOperation(op: DrawOperation.update, id: id, label: Self.labels[3])]
            let plan = DrawPlanner.plan(ops, in: doc, layout: LayeredLayout())
            let written = plan.writes.compactMap { write -> CanvasObject? in
                if case let .update(object) = write.op { return object }
                return nil
            }
            let next = try #require(written.first { $0.id == id })
            #expect(next.frame.origin == frame.origin)
            #expect((next.frame.height > frame.height) == grows, "\(author): \(next.frame)")
        }
    }
}
