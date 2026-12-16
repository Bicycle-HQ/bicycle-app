import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Whiteboard

/// A board saved before shapes were sized to their labels keeps its old
/// frames: on the Insertion Sort board the question diamond stayed 180 wide,
/// its label wrapped to five lines at the 80pt Excalidraw allows there and
/// spilled over its incoming arrow, and "already sorted" and "hand in hand"
/// had no room between their rows. `BoardRefit` is what `open(events:)` runs
/// over a saved board: shapes the app drew grow to fit, labelled row gaps
/// grow to hold their labels, and room is made by moving things, never by
/// overlapping them.
@Suite("BoardRefit — saved boards are refit when they open")
struct BoardRefitTests {
    static func node(_ id: String, _ label: String, _ frame: BoardRect, diamond: Bool = false,
                     author: CanvasObject.Author = .model) -> CanvasObject {
        var object = CanvasObject(id: id, kind: .node, frame: frame, label: label, author: author)
        if diamond { object.style.shape = DrawPlanner.decisionShape }
        return object
    }

    static func edge(_ from: String, _ to: String, _ label: String? = nil) -> CanvasObject {
        EdgeLabelPlacementTests.edge(from, to, label)
    }

    ///  with the refit applied.
    static func refitted(_ objects: [CanvasObject]) -> [CanvasObject] {
        let changed = Dictionary(uniqueKeysWithValues: BoardRefit.refit(objects).map { ($0.id, $0) })
        return objects.map { changed[$0.id] ?? $0 }
    }

    static func frame(_ id: String, in objects: [CanvasObject]) -> BoardRect {
        objects.first { $0.id == id }!.frame
    }

    static let question = "Question: How do you sort a hand of cards?"

    @Test("an undersized diamond grows around its centre across and from its top down; what is below moves down, what is beside moves out")
    func growsAndMakesRoom() {
        let before = [
            Self.node("q", Self.question, BoardRect(x: 300, y: 100, width: 180, height: 75), diamond: true),
            Self.node("left", "Left", BoardRect(x: 60, y: 100, width: 180, height: 64)),
            Self.node("right", "Right", BoardRect(x: 540, y: 100, width: 180, height: 64)),
            Self.node("below", "Below", BoardRect(x: 300, y: 260, width: 180, height: 64)),
        ]
        let after = Self.refitted(before)
        let q = Self.frame("q", in: after)
        let fit = LayoutMetrics.fittedSize(for: before[0])
        #expect(q.size == fit)
        #expect(q.midX == 390 && q.minY == 100, "\(q)")
        let dx = (fit.width - 180) / 2, dy = fit.height - 75
        #expect(Self.frame("left", in: after) == BoardRect(x: 60 - dx, y: 100, width: 180, height: 64))
        #expect(Self.frame("right", in: after) == BoardRect(x: 540 + dx, y: 100, width: 180, height: 64))
        #expect(Self.frame("below", in: after) == BoardRect(x: 300, y: 260 + dy, width: 180, height: 64))
        let shapes = after.map(\.frame)
        for (i, a) in shapes.enumerated() {
            for b in shapes.dropFirst(i + 1) { #expect(!a.intersects(b), "\(a) and \(b)") }
        }
    }

    @Test("a person-drawn shape is moved out of the way but never resized")
    func personShapesMoveButKeepTheirSize() {
        let person = Self.node(ElementMapping.mintedID(for: "p"), "A long label the person typed into their own box",
                               BoardRect(x: 300, y: 260, width: 120, height: 40), author: .user)
        let after = Self.refitted([
            Self.node("q", Self.question, BoardRect(x: 300, y: 100, width: 180, height: 75), diamond: true), person,
        ])
        let moved = Self.frame(person.id, in: after)
        #expect(moved.size == person.frame.size)
        #expect(moved.minY > person.frame.minY)
    }

    @Test("a row gap a labelled edge crosses grows to hold the label; an unlabelled one is left alone")
    func labelledGapGrows() {
        let before = [
            Self.node("a", "Top", BoardRect(x: 80, y: 80, width: 180, height: 64)),
            Self.node("b", "Middle", BoardRect(x: 80, y: 184, width: 180, height: 64)),
            Self.node("c", "Bottom", BoardRect(x: 80, y: 288, width: 180, height: 64)),
            Self.edge("a", "b", "already sorted"), Self.edge("b", "c"),
        ]
        let after = Self.refitted(before)
        let need = LayoutMetrics.rowGap(forEdgeLabel: "already sorted")
        #expect(need > LayoutMetrics.vGap)
        #expect(Self.frame("b", in: after).minY - Self.frame("a", in: after).maxY == need)
        // c rides down with b; its own unlabelled gap stays what it was.
        #expect(Self.frame("c", in: after).minY - Self.frame("b", in: after).maxY == 40)
    }

    @Test("two labelled siblings in one row are spread so their labels fit between the arrows")
    func siblingsSpread() {
        let before = EdgeLabelPlacementTests.insertionSortBoard()
        let after = Self.refitted(before)
        let order = Self.frame("order", in: after), rule = Self.frame("rule", in: after)
        #expect(rule.midX - order.midX >= LayoutMetrics.siblingSpacing("already sorted", "hand in hand") - 0.001)
    }

    @Test("spreading a labelled sibling carries what hangs below it, and leaves the other sibling's column alone")
    func spreadCarriesTheSubtree() {
        var before = EdgeLabelPlacementTests.insertionSortBoard()
        before += [
            Self.node("ruleChild", "Below rule", BoardRect(x: 300, y: 600, width: 180, height: 64)),
            Self.node("orderChild", "Below order", BoardRect(x: 80, y: 600, width: 180, height: 64)),
            Self.edge("rule", "ruleChild"), Self.edge("order", "orderChild"),
        ]
        let after = Self.refitted(before)
        let rule = Self.frame("rule", in: after), ruleChild = Self.frame("ruleChild", in: after)
        #expect(rule.minX > 300, "the sibling was not spread: \(rule)")
        #expect(ruleChild.midX == rule.midX, "rule moved to \(rule) but its child stayed at \(ruleChild)")
        #expect(Self.frame("order", in: after).minX == 80)
        #expect(Self.frame("orderChild", in: after).minX == 80)
    }

    @Test("a refit that has not settled within its passes writes nothing, so no open journals a half-done one")
    func unsettledRefitWritesNothing() {
        let board = EdgeLabelPlacementTests.insertionSortBoard()
        #expect(!BoardRefit.refit(board).isEmpty)
        #expect(BoardRefit.refit(board, maxPasses: 1).isEmpty)
    }

    @Test("refit is idempotent and deterministic, and leaves frameless objects and walk members alone")
    func idempotent() {
        var walk = Self.node("walk", "A walk", BoardRect(x: 600, y: 80, width: 300, height: 200))
        walk.style.shape = DrawPlanner.containerShape
        var member = Self.node("m", Self.question, BoardRect(x: 624, y: 120, width: 80, height: 40))
        member.parentID = "walk"
        let board = BoardRefitTests.realBoard() + [walk, member,
            CanvasObject(id: "loose", kind: .node, frame: .zero, label: Self.question, author: .model)]
        let once = Self.refitted(board)
        #expect(BoardRefit.refit(once).isEmpty, "\(BoardRefit.refit(once).map(\.id))")
        #expect(BoardRefit.refit(board) == BoardRefit.refit(board))
        let changed = Set(BoardRefit.refit(board).map(\.id))
        #expect(!changed.contains("loose"))
        #expect(Self.frame("m", in: once).size == member.frame.size)
        #expect(Self.frame("walk", in: once).size == walk.frame.size)
    }

    // MARK: The saved Insertion Sort board

    /// The Insertion Sort board's objects as journaled (board
    /// E6813BF6-CF55-4F8C-B505-45B939612920, the latest
    /// canvasObjectCreated/Updated per object; the sketch island left out).
    static func realBoard() -> [CanvasObject] {
        let json = """
        [
        {"author":"model","height":75,"id":"dbeb9_hook","kind":"node","label":"Question: How do you sort a hand of cards?","revision":1,"style":{"marker":"unverified","shape":"diamond"},"width":180,"x":80,"y":260},
        {"author":"model","height":75,"id":"dbeb9_landing","kind":"node","label":"Cost depends on how out of order","revision":0,"style":{},"width":180,"x":300,"y":1179},
        {"author":"model","height":75,"id":"dbeb9_nearly","kind":"node","label":"Nearly sorted: 500 vs 499,500 slides","revision":0,"style":{},"width":180,"x":300,"y":1024},
        {"author":"user","height":75,"id":"dbeb9_order","kind":"node","label":"Sorted hand: 5 comparisons, 0 shifts","revision":18,"style":{},"width":180,"x":-21.08998792866612,"y":432.8394096344705},
        {"author":"model","height":75,"id":"dbeb9_real","kind":"node","label":"Real libraries use insertion sort","revision":0,"style":{},"width":180,"x":300,"y":869},
        {"author":"model","height":75,"id":"dbeb9_rule","kind":"node","label":"Slide each new card left until it fits","revision":0,"style":{},"width":180,"x":300,"y":415},
        {"author":"model","height":64,"id":"dbeb9_scale","kind":"node","label":"1,000 cards: slides counter","revision":0,"style":{},"width":180,"x":300,"y":725},
        {"author":"model","height":100,"id":"dbeb9_start","kind":"node","label":"Insertion sort: sort your hands already know","revision":1,"style":{"fill":"note","stroke":"model"},"width":180,"x":80,"y":80},
        {"author":"model","height":75,"id":"dbeb9_walk","kind":"node","label":"Walk through hand 5,2,4,6,1,3","revision":0,"style":{},"width":180,"x":300,"y":570},
        {"author":"model","edgeLabel":"already sorted","from":"dbeb9_hook","height":0,"id":"edge:dbeb9_hook->dbeb9_order","kind":"edge","revision":0,"style":{},"to":"dbeb9_order","width":0,"x":0,"y":0},
        {"author":"model","edgeLabel":"hand in hand","from":"dbeb9_hook","height":0,"id":"edge:dbeb9_hook->dbeb9_rule","kind":"edge","revision":0,"style":{},"to":"dbeb9_rule","width":0,"x":0,"y":0},
        {"author":"model","from":"dbeb9_nearly","height":0,"id":"edge:dbeb9_nearly->dbeb9_landing","kind":"edge","revision":0,"style":{},"to":"dbeb9_landing","width":0,"x":0,"y":0},
        {"author":"model","from":"dbeb9_real","height":0,"id":"edge:dbeb9_real->dbeb9_nearly","kind":"edge","revision":0,"style":{},"to":"dbeb9_nearly","width":0,"x":0,"y":0},
        {"author":"model","from":"dbeb9_rule","height":0,"id":"edge:dbeb9_rule->dbeb9_walk","kind":"edge","revision":0,"style":{},"to":"dbeb9_walk","width":0,"x":0,"y":0},
        {"author":"model","from":"dbeb9_scale","height":0,"id":"edge:dbeb9_scale->dbeb9_real","kind":"edge","revision":0,"style":{},"to":"dbeb9_real","width":0,"x":0,"y":0},
        {"author":"model","from":"dbeb9_start","height":0,"id":"edge:dbeb9_start->dbeb9_hook","kind":"edge","revision":0,"style":{},"to":"dbeb9_hook","width":0,"x":0,"y":0},
        {"author":"model","from":"dbeb9_walk","height":0,"id":"edge:dbeb9_walk->dbeb9_scale","kind":"edge","revision":0,"style":{},"to":"dbeb9_scale","width":0,"x":0,"y":0}
        ]
        """
        return try! JSONDecoder().decode([CanvasObject].self, from: Data(json.utf8))
    }

    @Test("the saved Insertion Sort board, refit and rendered: labels clear, ends visible, arrows straight, the question inside its diamond")
    func realBoardRefits() throws {
        let objects = Self.refitted(Self.realBoard())
        let rendered = ElementMapping.render(objects)
        if let path = ProcessInfo.processInfo.environment["WHITEBOARD_DUMP_SCENE"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(rendered).write(to: URL(fileURLWithPath: path))
        }
        let pairs = EdgeLabelPlacementTests.labelledArrows(rendered)
        #expect(pairs.count == 2)
        let rects = pairs.map { EdgeLabelPlacementTests.excalidrawRect(of: $0.label, on: $0.arrow) }
        for (i, a) in rects.enumerated() {
            for b in rects.dropFirst(i + 1) { #expect(!a.intersects(b), "\(a) and \(b)") }
        }
        let shapes = objects.filter { $0.kind == .node }.map(\.frame)
        for (pair, rect) in zip(pairs, rects) {
            let ends = EdgeLabelPlacementTests.visibleEnds(of: EdgeLabelPlacementTests.polyline(pair.arrow), around: rect)
            #expect(min(ends.before, ends.after) >= EdgeRouter.minVisibleEnd, "\(pair.arrow.id): \(ends)")
            #expect(EdgeLabelPlacementTests.isStraight(EdgeLabelPlacementTests.polyline(pair.arrow)), "\(pair.arrow.id)")
            for shape in shapes { #expect(!rect.intersects(shape), "\(pair.arrow.id)'s label on \(shape)") }
        }
        let hook = Self.frame("dbeb9_hook", in: objects)
        let text = try #require(rendered.first { $0.id == "dbeb9_hook/label" })
        #expect(text.width <= ElementMapping.diamondTextWidth(in: hook.width))
        #expect(text.height <= ElementMapping.diamondTextHeight(in: hook.height))
        for (i, a) in shapes.enumerated() {
            for b in shapes.dropFirst(i + 1) { #expect(!a.intersects(b), "\(a) and \(b)") }
        }
    }
}
