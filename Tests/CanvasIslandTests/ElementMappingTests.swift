import Foundation
import Testing
@testable import Base
@testable import Whiteboard

// VOI-87 S7: the CanvasObject ⇄ Excalidraw element mapping and the semantic
// lift. Render is exact — a node becomes a rectangle plus a bound text
// element the way Excalidraw itself represents a labeled rectangle
// (container's `boundElements` ↔ text's `containerId`, verified against
// @excalidraw/excalidraw@0.18.1's
// dist/types/excalidraw/element/types.d.ts). Lift is conventional — the
// person draws freely and the mapping recognises what it can (rect → node,
// bound arrow → edge, bound text → label) and keeps the rest as decoration,
// never as an error.

@Suite("ElementMapping — render with identity, lift with conventions")
struct ElementMappingTests {

    // MARK: - Fixtures

    /// The canonical two-node-one-edge scene, styled, used by the render
    /// golden. Revision 0 throughout: the mapping never touches revision —
    /// revision management belongs to CanvasDocument.
    static func styledScene() -> [CanvasObject] {
        [
            CanvasObject(
                id: "n1", kind: .node, frame: BoardRect(x: 100, y: 100, width: 160, height: 80),
                label: "Alpha", style: CanvasObject.Style(fill: "model"), author: .model
            ),
            CanvasObject(
                id: "n2", kind: .node, frame: BoardRect(x: 400, y: 100, width: 160, height: 80),
                label: "Beta", style: CanvasObject.Style(fill: "user"), author: .user
            ),
            CanvasObject(
                id: "e1", kind: .edge, frame: BoardRect(x: 260, y: 140, width: 140, height: 0),
                author: .model,
                edge: CanvasObject.EdgePayload(from: "n1", to: "n2", edgeLabel: "calls")
            ),
        ]
    }

    static func jsonValue(_ data: Data) throws -> [Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [Any])
    }

    // MARK: - Render golden (decode-and-compare, not string equality)

    @Test("rendering a node+edge scene emits the exact golden element JSON")
    func renderGolden() throws {
        let rendered = ElementMapping.render(Self.styledScene())
        let encoded = try JSONEncoder().encode(rendered)

        // `version`/`versionNonce`/`seed`/`updated`/`isDeleted` were added
        // by VOI-43. Omitting them made Excalidraw compute `version: NaN`
        // on the next mutation of an app-rendered element and post that NaN
        // back across the bridge. The nonces here are the djb2 digest of the
        // ELEMENT id (`ElementMapping.stableDigest`, salted with "#seed" for
        // `seed`) — pinned as literals on purpose: if the derivation ever
        // stops being stable across processes, this golden is what says so.
        // `updated` is 1_700_000_000_000 + revision, and every object in
        // this fixture is at revision 0.
        //
        // Key names verified against @excalidraw/excalidraw@0.18.1,
        // dist/types/excalidraw/element/types.d.ts: `boundElements` on the
        // container ({id, type}), `containerId` on the bound text,
        // `startBinding`/`endBinding` on the arrow ({elementId, focus, gap}),
        // `customData` free-form on every element.
        //
        // The rest of `_ExcalidrawElementBase` — `angle`, `opacity`,
        // `strokeWidth`, `strokeStyle`, `fillStyle`, `roughness`,
        // `roundness`, `groupIds`, `frameId`, `index`, `link`, `locked` —
        // plus the text and arrow extras arrived with the second half of
        // VOI-43 (owner's hand-run 2026-09-03). Omitting them is what made
        // every app-drawn element invisible: Excalidraw's renderer reads
        // them directly, and `undefined` arithmetic is NaN. This literal
        // was updated deliberately, element by element, against the fields
        // dist/types/excalidraw/element/types.d.ts declares required.
        //
        // Re-pinned again for VOI-43's arrow-geometry and label-wrap fix
        // (owner's hand-run 2026-09-03): `e1`'s `x/y/points/width/height`
        // are no longer its own (always-`.zero`) frame verbatim — they are
        // computed from n1 and n2's real frames, boundary to boundary,
        // shrunk 4pt (`bindingGap`) at each end. n1 center (180,140), n2
        // center (480,140): a purely horizontal line, so the start is n1's
        // right edge (260) + 4 = 264, the end is n2's left edge (400) − 4 =
        // 396, width 132, height 0. Every bound label's `width`/`x` is now
        // the wrapped-line size ("Alpha"/"Beta"/"calls" each wrap to one
        // line of ≤16 chars, width = chars×11), centered in its container
        // instead of inset by a fixed 8pt — and `autoResize` is `false` on
        // bound text so Excalidraw keeps that computed width. The edge
        // label centers on the arrow's actual midpoint (330,140), not on
        // its frame's ill-defined center.
        //
        // Re-pinned for the insertion-sort board (labels drawn on top of
        // each other): label widths are Excalifont's measured advances
        // (`ElementMapping.labelWidth`) — "Alpha" 51.62, "Beta" 48.54,
        // "calls" 41.46 — not chars×11, and `e1` gains its label centre
        // (330,140) as a middle point, [66,0], because Excalidraw centres a
        // bound arrow label on the middle point of an odd-length arrow and
        // ignores the label's own x/y.
        let golden = """
        [
          {"angle":0,"backgroundColor":"#6741d9",
           "boundElements":[{"id":"n1/label","type":"text"},{"id":"e1","type":"arrow"}],
           "customData":{"author":"model","id":"n1","kind":"node"},
           "fillStyle":"solid","frameId":null,"groupIds":[],"height":80,
           "id":"n1","index":null,"isDeleted":false,"link":null,
           "locked":false,"opacity":100,"roughness":1,"roundness":{"type":3},
           "seed":2353832808,"strokeColor":"#1e1e1e","strokeStyle":"solid",
           "strokeWidth":2,"type":"rectangle","updated":1700000000000,
           "version":1,"versionNonce":5863588,"width":160,"x":100,"y":100},
          {"angle":0,"autoResize":false,"backgroundColor":"transparent",
           "boundElements":null,"containerId":"n1",
           "customData":{"author":"model","id":"n1","kind":"node"},
           "fillStyle":"solid","fontFamily":5,"fontSize":20,"frameId":null,
           "groupIds":[],"height":25,"id":"n1/label","index":null,
           "isDeleted":false,"lineHeight":1.25,"link":null,"locked":false,
           "opacity":100,"originalText":"Alpha","roughness":1,
           "roundness":null,"seed":144464599,"strokeColor":"#1e1e1e",
           "strokeStyle":"solid","strokeWidth":2,"text":"Alpha",
           "textAlign":"center","type":"text","updated":1700000000000,
           "version":1,"versionNonce":828247731,"verticalAlign":"middle",
           "width":51.62,"x":154.19,"y":127.5},
          {"angle":0,"backgroundColor":"#1971c2",
           "boundElements":[{"id":"n2/label","type":"text"},{"id":"e1","type":"arrow"}],
           "customData":{"author":"user","id":"n2","kind":"node"},
           "fillStyle":"solid","frameId":null,"groupIds":[],"height":80,
           "id":"n2","index":null,"isDeleted":false,"link":null,
           "locked":false,"opacity":100,"roughness":1,"roundness":{"type":3},
           "seed":2392968201,"strokeColor":"#1e1e1e","strokeStyle":"solid",
           "strokeWidth":2,"type":"rectangle","updated":1700000000000,
           "version":1,"versionNonce":5863589,"width":160,"x":400,"y":100},
          {"angle":0,"autoResize":false,"backgroundColor":"transparent",
           "boundElements":null,"containerId":"n2",
           "customData":{"author":"user","id":"n2","kind":"node"},
           "fillStyle":"solid","fontFamily":5,"fontSize":20,"frameId":null,
           "groupIds":[],"height":25,"id":"n2/label","index":null,
           "isDeleted":false,"lineHeight":1.25,"link":null,"locked":false,
           "opacity":100,"originalText":"Beta","roughness":1,"roundness":null,
           "seed":965720120,"strokeColor":"#1e1e1e","strokeStyle":"solid",
           "strokeWidth":2,"text":"Beta","textAlign":"center","type":"text",
           "updated":1700000000000,"version":1,"versionNonce":2119715700,
           "verticalAlign":"middle","width":48.54,"x":455.73,"y":127.5},
          {"angle":0,"backgroundColor":"transparent",
           "boundElements":[{"id":"e1/label","type":"text"}],
           "customData":{"author":"model","id":"e1","kind":"edge"},
           "elbowed":false,"endArrowhead":"arrow",
           "endBinding":{"elementId":"n2","focus":0,"gap":4},
           "fillStyle":"solid","frameId":null,"groupIds":[],"height":0,
           "id":"e1","index":null,"isDeleted":false,"lastCommittedPoint":null,
           "link":null,"locked":false,"opacity":100,"points":[[0,0],[66,0],[132,0]],
           "roughness":1,"roundness":{"type":2},"seed":3615522975,
           "startArrowhead":null,
           "startBinding":{"elementId":"n1","focus":0,"gap":4},
           "strokeColor":"#1e1e1e","strokeStyle":"solid","strokeWidth":2,
           "type":"arrow","updated":1700000000000,"version":1,
           "versionNonce":5863291,"width":132,"x":264,"y":140},
          {"angle":0,"autoResize":false,"backgroundColor":"transparent",
           "boundElements":null,"containerId":"e1",
           "customData":{"author":"model","id":"e1","kind":"edge"},
           "fillStyle":"solid","fontFamily":5,"fontSize":20,"frameId":null,
           "groupIds":[],"height":25,"id":"e1/label","index":null,
           "isDeleted":false,"lineHeight":1.25,"link":null,"locked":false,
           "opacity":100,"originalText":"calls","roughness":1,
           "roundness":null,"seed":1044710734,"strokeColor":"#1e1e1e",
           "strokeStyle":"solid","strokeWidth":2,"text":"calls",
           "textAlign":"center","type":"text","updated":1700000000000,
           "version":1,"versionNonce":3809317578,"verticalAlign":"middle",
           "width":41.46,"x":309.27,"y":127.5}
        ]
        """
        let got = try Self.jsonValue(encoded)
        let want = try Self.jsonValue(Data(golden.utf8))
        // Compared as `NSArray.isEqual` would on Apple platforms, and
        // structurally where there is no Objective-C runtime (WASI).
        // Identical on the Mac and under wasmtime: Whiteboard computes in
        // Base's Double geometry, not CGFloat (Float on wasm32).
        #expect(JSONObjectValues.isEqual(got, want))
    }

    @Test("every rendered element carries customData identity")
    func everyElementCarriesIdentity() {
        let rendered = ElementMapping.render(Self.styledScene())
        for element in rendered {
            #expect(!element.customData.id.isEmpty)
            #expect(!element.customData.kind.isEmpty)
        }
        // The label text carries its OBJECT's identity, not its own.
        let label = rendered.first { $0.id == "n1/label" }
        #expect(label?.customData.id == "n1")
    }

    @Test("a note renders as a rectangle with the note token as its fill")
    func noteRendersDistinct() {
        let note = CanvasObject(
            id: "note1", kind: .note, frame: BoardRect(x: 0, y: 0, width: 120, height: 60),
            label: "remember", author: .user
        )
        let node = CanvasObject(
            id: "n9", kind: .node, frame: BoardRect(x: 0, y: 100, width: 120, height: 60),
            author: .user
        )
        let rendered = ElementMapping.render([note, node])
        let noteRect = rendered.first { $0.id == "note1" }
        let nodeRect = rendered.first { $0.id == "n9" }
        #expect(noteRect?.type == "rectangle")
        #expect(noteRect?.backgroundColor == ElementMapping.tokenColors["note"])
        // A plain node with no fill token stays transparent — the note's
        // fill is what makes it distinct.
        #expect(nodeRect?.backgroundColor == "transparent")
    }

    @Test("a text object renders as a standalone text element, no container")
    func textRendersStandalone() {
        let text = CanvasObject(
            id: "t1", kind: .text, frame: BoardRect(x: 50, y: 400, width: 200, height: 30),
            label: "free text", author: .model
        )
        let rendered = ElementMapping.render([text])
        #expect(rendered.count == 1)
        #expect(rendered[0].type == "text")
        #expect(rendered[0].text == "free text")
        #expect(rendered[0].containerId == nil)
    }

    @Test("a node without a label emits one element, not an empty label")
    func unlabeledNodeEmitsOneElement() {
        let node = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            author: .user
        )
        #expect(ElementMapping.render([node]).count == 1)
    }

    @Test("groups and islands are canvas-level constructs — not rendered into the island")
    func groupAndIslandRenderNothing() {
        let group = CanvasObject(
            id: "g1", kind: .group, frame: BoardRect(x: 0, y: 0, width: 500, height: 500),
            author: .user
        )
        let island = CanvasObject(
            id: "i1", kind: .island, frame: BoardRect(x: 0, y: 0, width: 500, height: 500),
            author: .user, island: CanvasObject.IslandPayload(minimized: false)
        )
        #expect(ElementMapping.render([group, island]).isEmpty)
    }

    // MARK: - Lift golden (hand-built scene, every bucket asserted)

    /// 2 customData rects, 1 user rect, 1 bound arrow, 1 bound text label,
    /// 1 ellipse, 1 unbound arrow — the full bucket coverage in one scene.
    static func handBuiltScene() -> [MappableElement] {
        [
            MappableElement(
                id: "r1", type: "rectangle", x: 10, y: 20, width: 100, height: 50,
                customData: .init(id: "n1", kind: "node", author: "model")
            ),
            MappableElement(
                id: "r2", type: "rectangle", x: 300, y: 20, width: 100, height: 50,
                customData: .init(id: "n2", kind: "node", author: "model")
            ),
            MappableElement(id: "abc", type: "rectangle", x: 0, y: 200, width: 80, height: 40),
            MappableElement(
                id: "a1", type: "arrow", x: 110, y: 45, width: 190, height: 0,
                startBindingElementID: "r1", endBindingElementID: "r2"
            ),
            MappableElement(id: "t1", type: "text", x: 18, y: 32, width: 84, height: 25,
                            text: "hello", containerId: "r1"),
            MappableElement(id: "e9", type: "ellipse", x: 500, y: 500, width: 60, height: 60),
            MappableElement(id: "a2", type: "arrow", x: 0, y: 0, width: 50, height: 50,
                            startBindingElementID: "r1"),
        ]
    }

    @Test("lifting the hand-built scene fills every bucket as specified")
    func liftGolden() throws {
        let result = ElementMapping.lift(Self.handBuiltScene())

        let byID = Dictionary(uniqueKeysWithValues: result.objects.map { ($0.id, $0) })
        #expect(byID.count == 5)

        // customData rect → the object it names, frame from the element.
        let n1 = try #require(byID["n1"])
        #expect(n1.kind == .node)
        #expect(n1.author == .model)
        #expect(n1.frame == BoardRect(x: 10, y: 20, width: 100, height: 50))
        #expect(n1.label == "hello")
        #expect(n1.revision == 0)

        // Unknown rectangle → node, author .user, revision 0, minted id.
        let minted = try #require(byID["user-abc"])
        #expect(minted.kind == .node)
        #expect(minted.author == .user)
        #expect(minted.revision == 0)
        #expect(minted.frame == BoardRect(x: 0, y: 200, width: 80, height: 40))

        // Ellipse → node too.
        #expect(byID["user-e9"]?.kind == .node)

        // Bound arrow → edge whose from/to are the CanvasObject ids of the
        // bound elements (via their customData).
        let edge = try #require(byID["user-a1"])
        #expect(edge.kind == .edge)
        #expect(edge.author == .user)
        #expect(edge.edge?.from == "n1")
        #expect(edge.edge?.to == "n2")

        // Bound text → the container object's label, NOT a separate object.
        #expect(result.labels == ["n1": "hello"])
        #expect(byID["t1"] == nil)

        // Unbound arrow → decoration; kept, never an error.
        #expect(result.decorations == ["a2"])
    }

    @Test("freedraw and other unknown element types become decoration")
    func unknownTypesAreDecoration() {
        let elements = [
            MappableElement(id: "f1", type: "freedraw", x: 0, y: 0, width: 10, height: 10),
            MappableElement(id: "z1", type: "somethingNew", x: 0, y: 0, width: 5, height: 5),
        ]
        let result = ElementMapping.lift(elements)
        #expect(result.objects.isEmpty)
        #expect(result.decorations == ["f1", "z1"])
    }

    @Test("an arrow bound to an element that did not lift is decoration")
    func arrowToNowhereIsDecoration() {
        let elements = [
            MappableElement(id: "r1", type: "rectangle", x: 0, y: 0, width: 10, height: 10),
            MappableElement(id: "a1", type: "arrow", x: 0, y: 0, width: 10, height: 10,
                            startBindingElementID: "r1", endBindingElementID: "ghost"),
        ]
        let result = ElementMapping.lift(elements)
        #expect(result.objects.map(\.id) == ["user-r1"])
        #expect(result.decorations == ["a1"])
    }

    @Test("a text bound to a decoration container is itself decoration")
    func textBoundToDecorationIsDecoration() {
        let elements = [
            MappableElement(id: "f1", type: "freedraw", x: 0, y: 0, width: 10, height: 10),
            MappableElement(id: "t1", type: "text", x: 0, y: 0, width: 10, height: 10,
                            text: "orphan", containerId: "f1"),
        ]
        let result = ElementMapping.lift(elements)
        #expect(result.objects.isEmpty)
        #expect(result.labels.isEmpty)
        #expect(Set(result.decorations) == Set(["f1", "t1"]))
    }

    @Test("free text with neither customData nor container is decoration")
    func freeTextIsDecoration() {
        let elements = [
            MappableElement(id: "t1", type: "text", x: 0, y: 0, width: 10, height: 10,
                            text: "loose"),
        ]
        let result = ElementMapping.lift(elements)
        #expect(result.objects.isEmpty)
        #expect(result.decorations == ["t1"])
    }

    @Test("a text element with customData and no container is a text object")
    func customDataTextIsTextObject() throws {
        let elements = [
            MappableElement(id: "t1", type: "text", x: 1, y: 2, width: 30, height: 25,
                            text: "spoken", customData: .init(id: "t1", kind: "text", author: "model")),
        ]
        let result = ElementMapping.lift(elements)
        let object = try #require(result.objects.first)
        #expect(object.kind == .text)
        #expect(object.label == "spoken")
        #expect(result.decorations.isEmpty)
    }

    @Test("customData wins over the ellipse convention")
    func customDataWinsOverConvention() throws {
        let elements = [
            MappableElement(id: "e1", type: "ellipse", x: 0, y: 0, width: 10, height: 10,
                            customData: .init(id: "note7", kind: "note", author: "user")),
        ]
        let object = try #require(ElementMapping.lift(elements).objects.first)
        #expect(object.id == "note7")
        #expect(object.kind == .note)
    }

    @Test("a customData kind this build has never heard of is quarantined, not dropped")
    func unknownCustomDataKindIsQuarantined() throws {
        let elements = [
            MappableElement(id: "x1", type: "rectangle", x: 0, y: 0, width: 10, height: 10,
                            customData: .init(id: "s1", kind: "sparkle", author: "model")),
        ]
        let object = try #require(ElementMapping.lift(elements).objects.first)
        #expect(object.kind == .unknown(raw: "sparkle"))
    }

    // MARK: - Round trip

    // MARK: - Arrow geometry (VOI-43: no app-drawn edge had ever been visible)

    /// The evidence from the stored scene: every arrow render emitted had
    /// `x:0, y:0, width:0, height:0, points:[[0,0],[0,0]]` because the edge
    /// `CanvasObject` itself is always created with `frame: .zero`
    /// (`DrawPlanner` never lays out an edge) and render used to read the
    /// arrow's own frame verbatim instead of computing geometry from the
    /// two bound nodes' frames — which render already has, in `objects`.
    @Test("an edge between two placed nodes gets non-zero geometry on both nodes' boundaries")
    func edgeGetsBoundaryGeometry() throws {
        let n1 = CanvasObject(id: "n1", kind: .node, frame: BoardRect(x: 100, y: 100, width: 160, height: 80), author: .model)
        let n2 = CanvasObject(id: "n2", kind: .node, frame: BoardRect(x: 400, y: 100, width: 160, height: 80), author: .model)
        let e1 = CanvasObject(id: "e1", kind: .edge, frame: .zero, author: .model,
                              edge: CanvasObject.EdgePayload(from: "n1", to: "n2"))
        let rendered = ElementMapping.render([n1, n2, e1])
        let arrow = try #require(rendered.first { $0.id == "e1" })

        // Never the origin-dot the evidence describes.
        let points = try #require(arrow.points)
        #expect(points.count == 2)
        #expect(points[0] == [0, 0])
        #expect(points[1] != [0, 0], "a zero-length arrow is the exact defect being fixed")
        #expect(arrow.width > 0, "n1 and n2 sit 300pt apart horizontally — the arrow must span most of it")

        // Start sits on n1's right-facing boundary (x = 180 half-width from
        // its center at 180,140 = 260), inset by the 4pt binding gap.
        let n1BoundaryX = 100 + 160 // right edge of n1
        #expect(abs(arrow.x - Double(n1BoundaryX + 4)) < 0.5)
        #expect(abs(arrow.y - 140) < 0.5, "n1 and n2 share the same vertical center")

        // End sits on n2's left-facing boundary, inset by the gap on that side too.
        let end = BoardPoint(x: arrow.x + arrow.points![1][0], y: arrow.y + arrow.points![1][1])
        let n2BoundaryX = 400
        #expect(abs(end.x - Double(n2BoundaryX - 4)) < 0.5)
    }

    @Test("a self-edge does not crash and collapses to a single point rather than guessing a direction")
    func selfEdgeCollapsesToAPoint() throws {
        let n1 = CanvasObject(id: "n1", kind: .node, frame: BoardRect(x: 100, y: 100, width: 160, height: 80), author: .model)
        let selfEdge = CanvasObject(id: "e1", kind: .edge, frame: .zero, author: .model,
                                    edge: CanvasObject.EdgePayload(from: "n1", to: "n1"))
        let rendered = ElementMapping.render([n1, selfEdge])
        let arrow = try #require(rendered.first { $0.id == "e1" })
        #expect(arrow.width == 0)
        #expect(arrow.height == 0)
        #expect(arrow.x.isFinite && arrow.y.isFinite)
    }

    @Test("an edge to a missing endpoint falls back to a finite point instead of NaN")
    func edgeToMissingEndpointFallsBack() throws {
        let n1 = CanvasObject(id: "n1", kind: .node, frame: BoardRect(x: 100, y: 100, width: 160, height: 80), author: .model)
        let dangling = CanvasObject(id: "e1", kind: .edge, frame: BoardRect(x: 50, y: 50, width: 0, height: 0), author: .model,
                                    edge: CanvasObject.EdgePayload(from: "n1", to: "ghost"))
        let rendered = ElementMapping.render([n1, dangling])
        let arrow = try #require(rendered.first { $0.id == "e1" })
        #expect(arrow.x.isFinite && arrow.y.isFinite)
        #expect(arrow.width.isFinite && arrow.height.isFinite)
    }

    // MARK: - Label wrapping (VOI-43: a bound label used to overflow and clip)

    @Test("the wrap budget fits inside the bound-text width for nodes and notes")
    func wrapBudgetFitsWidth() throws {
        let inset = ElementMapping.labelInset
        #expect(ElementMapping.labelMaxLineWidth == Double(LayoutMetrics.nodeSize.width) - 2 * inset)
        // Every wrapped line fits the budget, measured in real Excalifont
        // widths — except a single word too long for it, kept whole.
        for line in ElementMapping.wrapLabel("Wired by VoicePipelineFactory in CanvasMac, then shipped") where line.contains(" ") {
            #expect(ElementMapping.labelWidth(line) <= ElementMapping.labelMaxLineWidth, "\(line) over budget")
        }
        // A full line at the budget is drawn at its whole width, not clipped.
        let node = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64),
            label: "Canvas macOS app", author: .model
        )
        let label = try #require(ElementMapping.render([node]).first { $0.id == "n1/label" })
        for line in (label.text ?? "").split(separator: "\n") where line.contains(" ") {
            #expect(ElementMapping.labelWidth(String(line)) <= label.width + 0.5, "\(line) clipped")
        }
    }

    @Test("a long label wraps at word boundaries and the node's bound text is sized to the wrapped lines")
    func longLabelWraps() throws {
        let node = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64),
            label: "Wired by VoicePipelineFactory in CanvasMac", author: .model
        )
        let rendered = ElementMapping.render([node])
        let label = try #require(rendered.first { $0.id == "n1/label" })
        let text = try #require(label.text)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count >= 3, "a 44-character label at ~16 chars/line needs at least 3 lines")
        // Word-boundary wrapping never splits a word — a single word longer
        // than the line budget (like "VoicePipelineFactory") stands alone
        // rather than being cut mid-word the way "ePipelineFactory i" was.
        for line in lines { #expect(line.count <= 16 || !line.contains(" ")) }
        // The original, unwrapped text is recoverable for editing.
        #expect(label.originalText == "Wired by VoicePipelineFactory in CanvasMac")
        // No word was silently dropped or truncated the way "ePipelineFactory i" was.
        #expect(text.replacingOccurrences(of: "\n", with: " ") == "Wired by VoicePipelineFactory in CanvasMac")
        #expect(label.height == Double(lines.count) * 25)
        #expect(label.autoResize == false, "bound text keeps the width the mapping computed for it")
    }

    @Test("render then lift returns equal objects — id, kind, author preserved")
    func roundTrip() throws {
        // Default style and revision 0: styles resolve one-way (token →
        // hex) and revision is CanvasDocument's job — the mapping carries
        // neither back, so the round-trip contract is over identity,
        // geometry and text.
        //
        // An edge's frame is no longer one of the things a round trip
        // preserves verbatim (VOI-43): render always RECOMPUTES it from the
        // endpoints' real frames rather than reading the edge's own, so an
        // edge is seeded here with the exact frame that computation
        // produces for these two node frames (boundary to boundary, 4pt
        // gap each end — see `ElementMappingTests.edgeGetsBoundaryGeometry`)
        // rather than an arbitrary one that would silently stop round-
        // tripping the moment the geometry fix landed.
        let scene = [
            CanvasObject(id: "n1", kind: .node,
                         frame: BoardRect(x: 100, y: 100, width: 160, height: 80),
                         label: "Alpha", author: .model),
            CanvasObject(id: "n2", kind: .node,
                         frame: BoardRect(x: 400, y: 100, width: 160, height: 80),
                         author: .user),
            CanvasObject(id: "e1", kind: .edge,
                         frame: BoardRect(x: 264, y: 140, width: 132, height: 0),
                         author: .model,
                         edge: CanvasObject.EdgePayload(from: "n1", to: "n2", edgeLabel: "calls")),
            CanvasObject(id: "note1", kind: .note,
                         frame: BoardRect(x: 10, y: 300, width: 120, height: 60),
                         label: "remember", author: .user),
            CanvasObject(id: "t1", kind: .text,
                         frame: BoardRect(x: 50, y: 400, width: 200, height: 30),
                         label: "free text", author: .model),
        ]

        let rendered = ElementMapping.render(scene)
        let result = ElementMapping.lift(rendered.map(\.mappable))

        let got = result.objects.sorted { $0.id < $1.id }
        let want = scene.sorted { $0.id < $1.id }
        #expect(got == want)
        #expect(result.decorations.isEmpty)
        // labels records only bound-text applications: the standalone text
        // object's content arrives as the object itself, not as a label.
        #expect(result.labels == ["n1": "Alpha", "e1": "calls", "note1": "remember"])
    }

    // MARK: - Containment (VOI-44: a node with children is a container)

    /// A container, its child container, and a leaf two levels down —
    /// frames shaped the way `LayeredLayout` nests them (padding on every
    /// side, label band at the top).
    static func nestedScene() -> [CanvasObject] {
        [
            CanvasObject(id: "p", kind: .node, frame: BoardRect(x: 0, y: 0, width: 400, height: 300),
                         label: "Gateway", author: .model),
            CanvasObject(id: "c", kind: .node, frame: BoardRect(x: 24, y: 52, width: 300, height: 200),
                         label: "Router", author: .model, parentID: "p"),
            CanvasObject(id: "g", kind: .node, frame: BoardRect(x: 48, y: 104, width: 180, height: 64),
                         label: "Table", author: .model, parentID: "c"),
        ]
    }

    @Test("a container renders as one rectangle under its own id, and each child names the node it sits in")
    func containerCarriesTheParentChain() throws {
        let rendered = ElementMapping.render(Self.nestedScene())
        let container = try #require(rendered.first { $0.id == "p" })
        #expect(container.type == "rectangle")
        #expect(container.customData.id == "p")
        #expect(container.customData.kind == "node")
        #expect(container.customData.parent == nil)
        #expect(rendered.first { $0.id == "c" }?.customData.parent == "p")
        #expect(rendered.first { $0.id == "g" }?.customData.parent == "c")
        // A bound label carries its object's identity, parent included.
        #expect(rendered.first { $0.id == "c/label" }?.customData.parent == "p")
    }

    @Test("render then lift keeps parentID intact for two levels of nesting")
    func containerRoundTripsWithParentChain() throws {
        let scene = Self.nestedScene()
        let result = ElementMapping.lift(ElementMapping.render(scene).map(\.mappable))
        let got = result.objects.sorted { $0.id < $1.id }
        #expect(got == scene.sorted { $0.id < $1.id })
        #expect(got.first { $0.id == "c" }?.parentID == "p")
        #expect(got.first { $0.id == "g" }?.parentID == "c")
        #expect(got.first { $0.id == "p" }?.parentID == nil)
        #expect(result.decorations.isEmpty)
    }

    @Test("a container's label sits in the band at the top, not centred over its children")
    func containerLabelSitsInTheBand() throws {
        let rendered = ElementMapping.render(Self.nestedScene())
        let label = try #require(rendered.first { $0.id == "p/label" })
        #expect(label.verticalAlign == "top")
        #expect(label.y >= 0)
        #expect(label.y + label.height <= LayoutMetrics.containerLabelBand,
                "the label stays inside the band the layout reserved for it")
        // A node with no children keeps the centred label it always had.
        let leaf = try #require(rendered.first { $0.id == "g/label" })
        #expect(leaf.verticalAlign == "middle")
        #expect(abs(leaf.y + leaf.height / 2 - 136) < 0.5, "centred in g's 104…168 frame")
    }

    @Test("a container label that wraps to three lines still clears the children below it")
    func wrappedContainerLabelClearsItsChildren() throws {
        // 37 characters, wrapping to "Session Store" / "And Token Cache" /
        // "Cluster": three lines of 25pt against a 28pt band floor, so the
        // band has to come from the label, not from the floor alone.
        let parent = CanvasObject(id: "p", kind: .node, frame: .zero,
                                  label: "Session Store And Token Cache Cluster", author: .model)
        let child = CanvasObject(id: "c", kind: .node, frame: .zero,
                                 label: "Redis", author: .model, parentID: "p")
        let frames = LayeredLayout().place(unplaced: [parent, child], placed: [], edges: [])
        var laidParent = parent
        laidParent.frame = try #require(frames["p"])
        var laidChild = child
        laidChild.frame = try #require(frames["c"])

        let rendered = ElementMapping.render([laidParent, laidChild])
        let label = try #require(rendered.first { $0.id == "p/label" })
        #expect(label.text?.split(separator: "\n").count == 3,
                "the fixture only tests anything if it really wraps to three lines")
        #expect(label.y >= laidParent.frame.minY)
        #expect(label.y + label.height <= laidChild.frame.minY,
                "a wrapped container label must not land on top of the first row of children")
    }
}

// MARK: - Excalidraw's bookkeeping fields (VOI-43)

/// The `version: NaN` defect. `ElementMapping.render` used to emit elements
/// with no `version`/`versionNonce`/`seed`/`updated`; Excalidraw then
/// computed `version: NaN` for them on the next mutation and posted that NaN
/// straight back across the bridge, where it was the exact non-finite leaf
/// `JSONBodySanitizer` had to paper over. These pin the fix at the source —
/// and pin the determinism `BoardCanvasCoordinator.pushScene` depends on.
@Suite("ElementMapping — version, seed and updated are finite and deterministic")
struct ElementMappingBookkeepingTests {

    @Test("every rendered element carries finite version, versionNonce, seed and updated")
    func bookkeepingFieldsAreFinite() throws {
        let rendered = ElementMapping.render(ElementMappingTests.styledScene())
        let data = try JSONEncoder().encode(rendered)
        let array = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(!array.isEmpty)
        for element in array {
            for key in ["version", "versionNonce", "seed", "updated"] {
                let number = try #require(element[key] as? NSNumber, "\(key) missing")
                #expect(number.doubleValue.isFinite, "\(key) is not finite")
                // int64Value: seeds and `updated` pass Int32.max, and Int is
                // 32 bits on wasm32.
                #expect(number.int64Value > 0, "\(key) is not positive")
            }
            #expect(element["isDeleted"] as? Bool == false)
        }
    }

    /// The property `pushScene` rests on: two renders of an UNCHANGED
    /// document must be byte-identical, or every remount would look like a
    /// change to Excalidraw and to the journal alike. This is why `updated`
    /// is derived from `revision` and the nonces from a stable digest rather
    /// than from a clock or from `hashValue`.
    @Test("two renders of an unchanged document are byte-identical")
    func rendersAreByteIdentical() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let first = try encoder.encode(ElementMapping.render(ElementMappingTests.styledScene()))
        let second = try encoder.encode(ElementMapping.render(ElementMappingTests.styledScene()))
        #expect(first == second)
    }

    @Test("updated moves with the object's revision, and only with it")
    func updatedTracksRevision() throws {
        var object = CanvasObject(id: "n1", kind: .node, frame: .zero, author: .model)
        let atZero = try #require(ElementMapping.render([object]).first)
        object.revision = 7
        let atSeven = try #require(ElementMapping.render([object]).first)
        #expect(atSeven.updated == atZero.updated + 7)
        #expect(atSeven.versionNonce == atZero.versionNonce, "the nonce is identity, not state")
        #expect(atSeven.seed == atZero.seed)
    }

    @Test("versionNonce and seed differ per element and are not the same number")
    func noncesAreDistinct() throws {
        let rendered = ElementMapping.render(ElementMappingTests.styledScene())
        let nonces = Set(rendered.map(\.versionNonce))
        #expect(nonces.count == rendered.count, "each element gets its own nonce")
        for element in rendered {
            #expect(element.seed != element.versionNonce)
        }
    }
}

// MARK: - Completeness (VOI-43, owner's hand-run 2026-09-03)

/// The invisible-element defect. Every app-rendered element reached the
/// island and was accepted — `applied 48 elements; scene now 47
/// non-deleted` — and not one of them ever appeared on screen, on any
/// board, while hand-drawn elements always did. The stored scenes say why:
/// the rendered rectangles carried `opacity: null, strokeWidth: null,
/// fillStyle: null, roundness: null, locked: null, frameId: null` and no
/// `angle`, `groupIds`, `strokeStyle`, `roughness` at all. Excalidraw
/// 0.18's renderer reads those fields directly (`element.opacity / 100`,
/// `element.strokeWidth`, `element.angle`), so `undefined` arithmetic gave
/// NaN, the element was never painted, and every bounds computed over it —
/// "Scroll back to content", zoom-to-fit — was NaN too. `api.updateScene`
/// does not normalise; only `restoreElements` does, and the app was not
/// calling it. So the renderer emits COMPLETE elements.
@Suite("ElementMapping — rendered elements are complete Excalidraw elements")
struct ElementMappingCompletenessTests {

    /// One object of every kind that renders, so the assertion covers a
    /// node, a note, an edge, and both label shapes plus standalone text.
    static func everyKind() -> [CanvasObject] {
        [
            CanvasObject(
                id: "n1", kind: .node, frame: BoardRect(x: 0, y: 0, width: 160, height: 80),
                label: "Alpha", author: .model
            ),
            CanvasObject(
                id: "n2", kind: .node, frame: BoardRect(x: 300, y: 0, width: 160, height: 80),
                author: .model
            ),
            CanvasObject(
                id: "note1", kind: .note, frame: BoardRect(x: 0, y: 200, width: 120, height: 60),
                label: "remember", author: .model
            ),
            CanvasObject(
                id: "t1", kind: .text, frame: BoardRect(x: 0, y: 400, width: 200, height: 25),
                label: "free text", author: .model
            ),
            CanvasObject(
                id: "e1", kind: .edge, frame: BoardRect(x: 160, y: 40, width: 140, height: 0),
                author: .model,
                edge: CanvasObject.EdgePayload(from: "n1", to: "n2", edgeLabel: "calls")
            ),
        ]
    }

    static func encoded(_ objects: [CanvasObject]) throws -> [[String: Any]] {
        let data = try JSONEncoder().encode(ElementMapping.render(objects))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    @Test("every rendered element carries the fields Excalidraw's renderer reads")
    func everyElementIsPaintable() throws {
        let elements = try Self.encoded(Self.everyKind())
        #expect(elements.count == 8)
        for element in elements {
            let id = element["id"] as? String ?? "?"
            for key in ["opacity", "strokeWidth", "angle", "roughness"] {
                let number = try #require(element[key] as? NSNumber, "\(id): \(key) missing")
                #expect(number.doubleValue.isFinite, "\(id): \(key) is not finite")
            }
            #expect(element["groupIds"] as? [String] != nil, "\(id): groupIds missing")
            #expect(element["strokeStyle"] as? String != nil, "\(id): strokeStyle missing")
            #expect(element["fillStyle"] as? String != nil, "\(id): fillStyle missing")
            #expect(element["locked"] as? Bool == false, "\(id): locked missing")
            #expect(element["isDeleted"] as? Bool == false, "\(id): isDeleted missing")
            // Nullable, but PRESENT: `undefined` and `null` are the same to
            // the renderer, and the same to a reader of the stored scene —
            // an absent key is what made this defect unreadable for weeks.
            for key in ["frameId", "link", "roundness", "index"] {
                #expect(element.keys.contains(key), "\(id): \(key) missing")
            }
        }
    }

    @Test("a rectangle is rounded, an arrow is proportionally rounded, text is not")
    func roundnessPerType() throws {
        let byID = try Self.encoded(Self.everyKind())
            .reduce(into: [String: [String: Any]]()) { $0[$1["id"] as! String] = $1 }
        #expect((byID["n1"]?["roundness"] as? [String: Int])?["type"] == 3)
        #expect((byID["e1"]?["roundness"] as? [String: Int])?["type"] == 2)
        #expect(byID["n1/label"]?["roundness"] is NSNull)
    }

    @Test("a text element carries the type metrics Excalidraw measures with")
    func textCarriesTypeMetrics() throws {
        let byID = try Self.encoded(Self.everyKind())
            .reduce(into: [String: [String: Any]]()) { $0[$1["id"] as! String] = $1 }
        let label = try #require(byID["n1/label"])
        #expect(label["fontSize"] as? Int == 20)
        // Excalifont — `FONT_FAMILY.Excalifont === 5`, Excalidraw 0.18.1's
        // own DEFAULT_FONT_FAMILY, and one of the faces the island bundles
        // (web/excalidraw-island/public/fonts/Excalifont).
        #expect(label["fontFamily"] as? Int == 5)
        #expect(label["textAlign"] as? String == "center")
        #expect(label["verticalAlign"] as? String == "middle")
        #expect(label["lineHeight"] as? Double == 1.25)
        // Bound text keeps the width THIS mapping computed for its wrapped
        // lines (VOI-43) — autoResize would let Excalidraw re-measure and
        // overwrite that the moment the scene mounts.
        #expect(label["autoResize"] as? Bool == false)
        #expect(label["originalText"] as? String == "Alpha")
        #expect(label["containerId"] as? String == "n1")
        // A standalone text object is bound to nothing, and says so.
        #expect(byID["t1"]?["containerId"] is NSNull)
    }

    @Test("an arrow carries its arrowheads and is not elbowed")
    func arrowCarriesArrowheads() throws {
        let byID = try Self.encoded(Self.everyKind())
            .reduce(into: [String: [String: Any]]()) { $0[$1["id"] as! String] = $1 }
        let arrow = try #require(byID["e1"])
        #expect(arrow["startArrowhead"] is NSNull)
        #expect(arrow["endArrowhead"] as? String == "arrow")
        #expect(arrow["elbowed"] as? Bool == false)
        #expect(arrow["lastCommittedPoint"] is NSNull)
        // Shape-only fields stay off shapes that cannot have them.
        #expect(byID["n1"]?.keys.contains("points") == false)
        #expect(byID["n1"]?.keys.contains("fontSize") == false)
    }
}
