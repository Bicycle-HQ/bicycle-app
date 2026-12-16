import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Compose

// VOI-229 S6 (owner's ruling Q10): whiteboard elements as cue rows, the
// whiteboard table on a whiteboard turn, and reserved ids for what is about
// to be drawn.

enum WhiteboardFixtures {
    static let sketch = "island-sketch"

    static func node(_ id: String, _ label: String?, x: Double = 0, y: Double = 0,
                     kind: CanvasObject.Kind = .node, hidden: Bool = false) -> CanvasObject {
        CanvasObject(id: id, kind: kind, frame: BoardRect(x: x, y: y, width: 80, height: 40), label: label,
                     author: .model, hidden: hidden)
    }

    static func edge(_ from: String, _ to: String, label: String?) -> CanvasObject {
        CanvasObject(id: "edge:\(from)->\(to)", kind: .edge, frame: .zero, author: .model,
                     edge: CanvasObject.EdgePayload(from: from, to: to, edgeLabel: label))
    }

    static func sketchIsland(_ id: String = sketch) -> CanvasObject {
        CanvasObject(id: id, kind: .island, frame: BoardRect(x: 0, y: 0, width: 400, height: 300), author: .model,
                     island: CanvasObject.IslandPayload(minimized: false,
                                                        islandType: NativeIslandCatalog.excalidraw.type))
    }

    /// Session C's sketch: A, B on the first row, C and D on the second, a
    /// labelled arrow, an unlabelled arrow, an unlabelled shape, a hidden
    /// node and a conversation link to an island.
    static var board: [CanvasObject] {
        [
            sketchIsland(),
            CueTableTests.island("answer-9", text: nil),
            node("d", "D", x: 200, y: 100),
            node("c", "C", x: 0, y: 110),
            node("b", "B", x: 200, y: 0),
            node("a", "A", x: 0, y: 5),
            node("blob", nil, x: 400, y: 0),
            node("ghost", "Ghost", x: 0, y: 300, hidden: true),
            node("user-xYz-1", "Queue", x: 0, y: 200, kind: .text),
            edge("a", "c", label: "when found"),
            edge("b", "d", label: nil),
            edge("a", "answer-9", label: "asked"),
            edge("ghost", "a", label: "hidden end"),
        ]
    }
}

@Suite("CueTable whiteboard")
struct WhiteboardCueTableTests {
    typealias F = WhiteboardFixtures

    @Test("labelled objects only, in reading order, then labelled edges; islands, hidden and links left out")
    func rowsAndOrder() {
        let table = CueTable.whiteboard(F.sketch, objects: F.board)
        #expect(table.surface == .whiteboard)
        #expect(table.rows.map(\.address.part) == ["a", "b", "c", "d", "user-xYz-1", "edge:a->c"])
        #expect(table.rows.allSatisfy { $0.address.surface == F.sketch })
        #expect(table.rows.map(\.key) == ["a", "b", "c", "d", "w1", "w2"],
                "a person-drawn id and an edge id are not keys, so they get aliases")
        let labels = Dictionary(uniqueKeysWithValues: table.rows.map { ($0.key, $0.label) })
        #expect(labels["c"] == "node \"C\"")
        #expect(labels["w1"] == "text \"Queue\"")
        #expect(labels["w2"] == "arrow \"A → C: when found\"")
    }

    @Test("selection first, then what was lit, then reading order")
    func selectionAndLitFirst() {
        let table = CueTable.whiteboard(F.sketch, objects: F.board, selected: ["d"], lit: ["c", "d", "ghost"])
        #expect(table.rows.prefix(3).map(\.key) == ["d", "c", "a"])
    }

    @Test("at most twelve rows; aliases skip an id on the board; tag-name ids get an alias")
    func capAndAliases() {
        var objects = (1...20).map { F.node("n\($0)", "Node \($0)", x: Double($0) * 10) }
        objects.insert(F.node("invoke", "Tool tag", x: -20), at: 0)
        objects.insert(F.node("user-1", "Drawn", x: -10), at: 0)
        objects.append(F.node("w1", "Real w1", y: 900))
        let table = CueTable.whiteboard(F.sketch, objects: objects)
        #expect(table.rows.count == 12)
        #expect(table.rows.prefix(3).map(\.key) == ["w2", "w3", "n1"],
                "invoke and user-1 are aliased, and w1 is a real id")
        #expect(table.rows.prefix(2).map(\.address.part) == ["invoke", "user-1"])
    }

    @Test("a label is cut at 40 characters on a word boundary")
    func labelCut() {
        let long = "The queue that holds every request until a worker frees up"
        let table = CueTable.whiteboard(F.sketch, objects: [F.node("q", long)])
        #expect(table.rows.first?.label == "node \"The queue that holds every request until\"")
    }

    @Test("reserving: an unknown valid key is an address on the whiteboard; tag names and bad keys are not")
    func reserving() {
        let reserving = CueTable.whiteboard(F.sketch, objects: F.board, reserving: true)
        #expect(reserving.reservedSurface == F.sketch)
        #expect(reserving.address(for: "queue") == Address(surface: F.sketch, part: "queue"))
        #expect(reserving.address(for: "c") == Address(surface: F.sketch, part: "c"))
        #expect(reserving.address(for: "invoke") == nil)
        #expect(reserving.address(for: "a-b") == nil)

        let plain = CueTable.whiteboard(F.sketch, objects: F.board)
        #expect(plain.address(for: "queue") == nil)
        #expect(CueTable.island("answer-1", document: "root = Card([a])\na = TextContent(\"A\")")
            .address(for: "queue") == nil)
    }

    @Test("S6 fix 3: an element on the board in no row is a plain cue, never a reserved id")
    func existingNonRowIDIsPlain() {
        var objects = (1...12).map { F.node("n\($0)", "Node \($0)", x: Double($0) * 10) }
        objects.append(F.node("worker", "Worker", y: 900))
        objects.append(F.node("blank", nil, y: 950))
        let reserving = CueTable.whiteboard(F.sketch, objects: objects, reserving: true)
        #expect(!reserving.rows.map(\.key).contains("worker"), "the 13th labelled node is beyond the cap")
        #expect(ReservedCue.extract(from: "Then ⟨hl:worker⟩a worker takes ⟨hl:blank⟩this one.",
                                    table: reserving) == [])
        #expect(ReservedCue.extract(from: "And ⟨hl:queue⟩the queue.", table: reserving)
            == [ReservedPart(id: "queue", words: "the queue.")])
        let plain = CueTable.whiteboard(F.sketch, objects: objects)
        #expect(plain.address(for: "worker") == Address(surface: F.sketch, part: "worker"))
        #expect(plain.address(for: "queue") == nil)
    }

    @Test("the whiteboard prompt block has the whiteboard rules, and the reserve rule only when reserving")
    func promptBlock() {
        let plain = CueTable.whiteboard(F.sketch, objects: [F.node("c", "C")])
        #expect(plain.promptBlock == """
        Elements on the whiteboard. The whiteboard lights up an element while you talk about it only when you \
        mark it: whenever a sentence talks about one of these elements, write ⟨hl:id⟩ right before the words \
        that name it. Mark each element you talk about, at most one marker per sentence. Only use ids from \
        this list. The markers are not spoken.
        Example: "⟨hl:c⟩C is the part to look at first."
        - c: node "C"
        """)
        let reserving = CueTable.whiteboard(F.sketch, objects: [F.node("c", "C")], reserving: true)
        #expect(reserving.promptBlock.contains("To point at something that is about to be drawn, write "
            + "⟨hl:new_id⟩ with a new short id of letters, digits and underscores that is not in the list; "
            + "the drawing will use that id. A new id names a box, not an arrow."))
        #expect(!plain.promptBlock.contains("about to be drawn"))
    }
}

@Suite("Whiteboard cue mirror")
struct WhiteboardCueMirrorTests {
    typealias F = WhiteboardFixtures

    static func mirror(_ objects: [CanvasObject]) -> BoardContextMirror {
        let mirror = BoardContextMirror()
        mirror.update(objects: objects, appended: nil)
        return mirror
    }

    @Test("the whiteboard in view gives the whiteboard table, not reserving")
    func sketchInView() {
        let mirror = Self.mirror(F.board)
        mirror.islandInViewChanged(F.sketch)
        let table = mirror.cueTable(anchor: nil)
        #expect(table?.surface == .whiteboard)
        #expect(table?.reservedSurface == nil)
        #expect(table?.rows.first?.address == Address(surface: F.sketch, part: "a"))
    }

    @Test("a whiteboard turn with a document island in view gives a reserving whiteboard table, even with no rows")
    func whiteboardTurnWins() {
        let mirror = Self.mirror([F.sketchIsland(), CueTableTests.island("answer-1", text: CueTableTests.document)])
        mirror.islandInViewChanged("answer-1")
        #expect(mirror.cueTable(anchor: nil)?.surface == .island)
        let table = mirror.cueTable(anchor: nil, whiteboardTurn: true)
        #expect(table?.surface == .whiteboard)
        #expect(table?.rows.isEmpty == true)
        #expect(table?.reservedSurface == F.sketch)
    }

    @Test("the anchor island wins over the whiteboard in view when the turn is not a whiteboard turn")
    func anchorWins() {
        let mirror = Self.mirror(F.board + [CueTableTests.island("answer-1", text: CueTableTests.document)])
        mirror.islandInViewChanged(F.sketch)
        let table = mirror.cueTable(anchor: TurnAnchor(islandID: "answer-1", blockID: "f1"))
        #expect(table?.surface == .island)
        #expect(table?.rows.first?.address.surface == "answer-1")
    }

    @Test("with no sketch island yet, the table points at the catalog's sketch id")
    func catalogFallback() {
        let mirror = Self.mirror([F.node("c", "C")])
        let table = mirror.cueTable(anchor: nil, whiteboardTurn: true)
        #expect(table?.reservedSurface == NativeIslandCatalog.excalidraw.objectID)
        #expect(table?.rows.first?.address == Address(surface: NativeIslandCatalog.excalidraw.objectID, part: "c"))
    }

    @Test("the selection and what was lit put their rows first")
    func selectionAndLit() {
        let mirror = Self.mirror(F.board)
        mirror.islandInViewChanged(F.sketch)
        mirror.whiteboardLit(["c"])
        #expect(mirror.cueTable(anchor: nil)?.rows.first?.key == "c")
        mirror.sketchSelectionChanged(["d"])
        #expect(mirror.cueTable(anchor: nil)?.rows.prefix(2).map(\.key) == ["d", "c"])
    }
}
