import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Whiteboard

/// The "Insertion Sort Visualization" board: "already sorted" (hook → order,
/// straight down) and "hand in hand" (hook → rule, diagonal) drew on top of
/// each other. `EdgeRouter` had picked two clear boxes, but Excalidraw never
/// reads a bound arrow label's x/y: 0.18.1's
/// `LinearElementEditor.getBoundTextElementPosition` centres the label on the
/// arrow's middle point (odd point count) or on the middle of its middle
/// segment (even), and every arrow we drew had two points — so both labels
/// landed on their arrow's midpoint, at the same y, 33pt apart in x.
///
/// The router now bends each labelled arrow through the centre it chose, as
/// the arrow's middle point, so Excalidraw's own rule puts the label there.
/// These tests read every label box the way Excalidraw does — from the
/// rendered arrow points, through `ElementMapping.boundLabelCenter` — and
/// never from the x/y the mapping stored. src/edge-labels.test.mjs checks the
/// same fixture against the real library.
@Suite("Edge labels sit where Excalidraw puts them")
struct EdgeLabelPlacementTests {
    static func node(_ id: String, _ label: String, frame: BoardRect = .zero) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: frame, label: label, author: .model)
    }

    static func edge(_ from: String, _ to: String, _ label: String? = nil) -> CanvasObject {
        CanvasObject(id: DrawPlanner.edgeID(from: from, to: to), kind: .edge, frame: .zero, author: .model,
                     edge: .init(from: from, to: to, edgeLabel: label))
    }

    static func laidOut(_ objects: [CanvasObject]) -> [CanvasObject] {
        let frames = LayeredLayout().place(unplaced: objects.filter { $0.kind != .edge }, placed: [],
                                           edges: objects.compactMap(\.edge))
        return objects.map { object in
            var placed = object
            if let frame = frames[object.id] { placed.frame = frame }
            return placed
        }
    }

    /// The board as hand placed: order straight below hook, rule below and
    /// to the right of it, too close for both labels. The fixture scene is
    /// this after `BoardRefit`, which is what opening a saved board does.
    static func insertionSortBoard() -> [CanvasObject] {
        [
            node("hook", "Pick the next card", frame: BoardRect(x: 80, y: 269, width: 180, height: 64)),
            node("order", "Shift larger cards right", frame: BoardRect(x: 80, y: 417, width: 180, height: 64)),
            node("rule", "Insert into the gap", frame: BoardRect(x: 300, y: 417, width: 180, height: 64)),
            edge("hook", "order", "already sorted"),
            edge("hook", "rule", "hand in hand"),
        ]
    }

    /// The scene src/fixtures/edge-labels.json is rendered from: the
    /// insertion-sort board, the same two edges laid out, a column whose skip
    /// edge takes a side lane, two labels leaving one diamond, three labels
    /// leaving one diamond, and every shape `ShapeFitTests` fits (the last
    /// two scenes carry the rectangle and diamond labels the contract test
    /// hands to Excalidraw's own text-container rules).
    static func fixtureScenes() -> [[CanvasObject]] {
        var diamond = node("risk", "Risky or background?")
        diamond.style.shape = DrawPlanner.decisionShape
        return [
            BoardRefitTests.refitted(insertionSortBoard()),
            laidOut([
                node("hook", "Pick the next card"), node("order", "Shift larger cards right"),
                node("rule", "Insert into the gap"),
                edge("hook", "order", "already sorted"), edge("hook", "rule", "hand in hand"),
            ]),
            laidOut([
                node("ask", "Decision needed?"), node("route", "System One routes it"),
                node("fast", "Fast routing & reply"), node("speak", "Answer via voice"),
                edge("ask", "route", "has a decision"), edge("route", "fast"), edge("fast", "speak"),
                edge("ask", "speak", "none, just answer"),
            ]),
            laidOut([
                diamond, node("speak", "Answer via voice"), node("gate", "Confirmation gate asks"),
                edge("risk", "speak", "safe"), edge("risk", "gate", "risky / background"),
            ]),
            threeLabelsOutOfOneDiamond(),
            ShapeFitTests.fitScene(),
            ShapeFitTests.containerScene(),
            BoardRefitTests.refitted(BoardRefitTests.realBoard()),
            LoopBoardTests.laidOut(),
        ]
    }

    static func threeLabelsOutOfOneDiamond() -> [CanvasObject] {
        var fork = node("fork", "Which way?")
        fork.style.shape = DrawPlanner.decisionShape
        return laidOut([
            fork, node("left", "Go left"), node("middle", "Go straight"), node("right", "Go right"),
            edge("fork", "left", "the short way"), edge("fork", "middle", "the long way"),
            edge("fork", "right", "the scenic way"),
        ])
    }

    /// An arrow's points, absolute.
    static func polyline(_ arrow: ElementMapping.RenderedElement) -> [BoardPoint] {
        (arrow.points ?? []).map { BoardPoint(x: arrow.x + $0[0], y: arrow.y + $0[1]) }
    }

    /// Where Excalidraw draws `label`, bound to `arrow`: its rendered size,
    /// centred by Excalidraw's rule — never the x/y the mapping stored.
    static func excalidrawRect(of label: ElementMapping.RenderedElement,
                               on arrow: ElementMapping.RenderedElement) -> BoardRect {
        let center = ElementMapping.boundLabelCenter(ofArrowPoints: polyline(arrow))
        return BoardRect(x: center.x - label.width / 2, y: center.y - label.height / 2,
                      width: label.width, height: label.height)
    }

    /// Every (arrow, label) pair in `rendered`.
    static func labelledArrows(_ rendered: [ElementMapping.RenderedElement])
        -> [(arrow: ElementMapping.RenderedElement, label: ElementMapping.RenderedElement)] {
        rendered.filter { $0.type == "arrow" }.compactMap { arrow in
            rendered.first { $0.type == "text" && $0.containerId == arrow.id }.map { (arrow, $0) }
        }
    }

    // MARK: The rule

    @Test("an empty edge label is no label: a plain two-point arrow, no text, routed around the labels that exist")
    func emptyLabelIsNoLabel() {
        let objects = Self.laidOut([Self.node("a", "A"), Self.node("b", "B"), Self.edge("a", "b", "")])
        let rendered = ElementMapping.render(objects)
        let arrow = rendered.first { $0.type == "arrow" }!
        #expect(arrow.points?.count == 2, "\(arrow.points ?? [])")
        #expect(arrow.boundElements == nil)
        #expect(!rendered.contains { $0.containerId == arrow.id })
    }

    @Test("boundLabelCenter is Excalidraw's rule: the middle point when odd, the middle segment's middle when even")
    func boundLabelCenterRule() {
        let p = [BoardPoint(x: 0, y: 0), BoardPoint(x: 10, y: 40), BoardPoint(x: 50, y: 40), BoardPoint(x: 50, y: 100),
                 BoardPoint(x: 90, y: 100)]
        #expect(ElementMapping.boundLabelCenter(ofArrowPoints: Array(p.prefix(2))) == BoardPoint(x: 5, y: 20))
        #expect(ElementMapping.boundLabelCenter(ofArrowPoints: Array(p.prefix(3))) == BoardPoint(x: 10, y: 40))
        #expect(ElementMapping.boundLabelCenter(ofArrowPoints: Array(p.prefix(4))) == BoardPoint(x: 30, y: 40))
        #expect(ElementMapping.boundLabelCenter(ofArrowPoints: p) == BoardPoint(x: 50, y: 40))
    }

    // MARK: Glyph widths

    @Test("label widths are Excalifont's at 20px, as canvas measureText reports them",
          arguments: [("already sorted", 142.4), ("and in hand", 111.0),
                      ("abcdefghijklmnopqrstuvwxyz", 271.8), ("ABCDEFGHIJKLMNOPQRSTUVWXYZ", 354.9),
                      ("0123456789", 121.3), ("mmmmmmmmmm", 132.6), ("iiiiiiiiii", 48.8)])
    func labelWidthMatchesExcalifont(text: String, measured: Double) {
        #expect(abs(ElementMapping.labelWidth(text) - measured) <= 1, "\(text): \(ElementMapping.labelWidth(text))")
    }

    @Test("a character Excalifont does not draw falls back to a conservative 13pt")
    func unknownCharacterFallsBack() {
        #expect(ElementMapping.labelWidth("\u{4E00}\u{4E01}") == 26)
        #expect(ElementMapping.labelWidth("") == 0)
    }

    // MARK: The board

    @Test("the insertion-sort labels do not overlap where Excalidraw draws them, as saved or laid out")
    func insertionSortLabelsDoNotOverlap() throws {
        for scene in Self.fixtureScenes().prefix(2) {
            let rendered = ElementMapping.render(scene)
            let pairs = Self.labelledArrows(rendered)
            let sorted = try #require(pairs.first { $0.arrow.id == DrawPlanner.edgeID(from: "hook", to: "order") })
            let hand = try #require(pairs.first { $0.arrow.id == DrawPlanner.edgeID(from: "hook", to: "rule") })
            let a = Self.excalidrawRect(of: sorted.label, on: sorted.arrow)
            let b = Self.excalidrawRect(of: hand.label, on: hand.arrow)
            #expect(!a.intersects(b), "Excalidraw draws \(a) and \(b)")
        }
    }

    @Test("every labelled arrow has an odd point count and its label's x/y is Excalidraw's")
    func storedPositionIsExcalidrawsPosition() {
        for scene in Self.fixtureScenes() {
            for (arrow, label) in Self.labelledArrows(ElementMapping.render(scene)) {
                #expect((arrow.points ?? []).count % 2 == 1, "\(arrow.id) has \(arrow.points ?? [])")
                let expected = Self.excalidrawRect(of: label, on: arrow)
                #expect(abs(label.x - expected.minX) < 0.001 && abs(label.y - expected.minY) < 0.001,
                        "\(label.id) stored at (\(label.x), \(label.y)), Excalidraw draws it at \(expected.origin)")
                #expect(label.width == ElementMapping.labelWidth(label.text ?? ""))
            }
        }
    }

    @Test("no two edge labels in the fixture scenes overlap where Excalidraw draws them")
    func noFixtureLabelsOverlap() {
        for scene in Self.fixtureScenes() {
            let rects = Self.labelledArrows(ElementMapping.render(scene)).map { (Self.excalidrawRect(of: $0.label, on: $0.arrow), $0.arrow.id) }
            for (i, a) in rects.enumerated() {
                for b in rects.dropFirst(i + 1) {
                    #expect(!a.0.intersects(b.0), "\(a.1) and \(b.1) labels overlap: \(a.0) and \(b.0)")
                }
            }
        }
    }

    // MARK: The arrow either side of its label

    /// How much of `path` Excalidraw draws before and after the box it blanks
    /// behind a label: walked from each end until it meets `label` grown by
    /// `labelMaskPadding`, 0.25pt at a time. Deliberately not the router's
    /// own clipping.
    static func visibleEnds(of path: [BoardPoint], around label: BoardRect) -> (before: Double, after: Double) {
        let mask = label.insetBy(dx: -EdgeRouter.labelMaskPadding, dy: -EdgeRouter.labelMaskPadding)
        func walk(_ points: [BoardPoint]) -> Double {
            var length: Double = 0
            for (a, b) in zip(points, points.dropFirst()) {
                let span = hypot(b.x - a.x, b.y - a.y)
                let steps = max(Int(span * 4), 1)
                for step in 0..<steps {
                    let t = Double(step) / Double(steps)
                    if mask.contains(BoardPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)) { return length }
                    length += span / Double(steps)
                }
            }
            return length
        }
        return (walk(path), walk(path.reversed()))
    }

    @Test("every labelled arrow in every fixture scene keeps its visible ends either side of the label")
    func everyArrowKeepsItsEnds() {
        for scene in Self.fixtureScenes() {
            for (arrow, label) in Self.labelledArrows(ElementMapping.render(scene)) {
                let ends = Self.visibleEnds(of: Self.polyline(arrow), around: Self.excalidrawRect(of: label, on: arrow))
                #expect(min(ends.before, ends.after) >= EdgeRouter.minVisibleEnd,
                        "\(arrow.id): \(ends.before) before and \(ends.after) after its label")
            }
        }
    }

    @Test("the refit insertion-sort labels share a row, each at its own arrow's middle")
    func siblingsSpreadOnOneRow() throws {
        let rendered = ElementMapping.render(Self.fixtureScenes()[0])
        let pairs = Self.labelledArrows(rendered)
        let sorted = try #require(pairs.first { $0.arrow.id == DrawPlanner.edgeID(from: "hook", to: "order") })
        let hand = try #require(pairs.first { $0.arrow.id == DrawPlanner.edgeID(from: "hook", to: "rule") })
        let a = Self.excalidrawRect(of: sorted.label, on: sorted.arrow)
        let b = Self.excalidrawRect(of: hand.label, on: hand.arrow)
        #expect(a.midY == b.midY, "staggered: \(a) and \(b)")
        #expect(a.maxX <= b.minX, "\(a) and \(b)")
        for (pair, rect) in [(sorted, a), (hand, b)] {
            let path = Self.polyline(pair.arrow)
            let middle = BoardPoint(x: (path[0].x + path[2].x) / 2, y: (path[0].y + path[2].y) / 2)
            #expect(hypot(rect.midX - middle.x, rect.midY - middle.y) <= 0.001, "\(rect) from \(middle)")
        }
    }

    @Test("three labelled edges out of one diamond: every label clear of the others, every arrow keeping its ends")
    func threeSiblings() {
        let rendered = ElementMapping.render(Self.threeLabelsOutOfOneDiamond())
        let pairs = Self.labelledArrows(rendered)
        #expect(pairs.count == 3)
        let rects = pairs.map { Self.excalidrawRect(of: $0.label, on: $0.arrow) }
        for (i, a) in rects.enumerated() {
            for b in rects.dropFirst(i + 1) { #expect(!a.intersects(b), "\(a) and \(b)") }
        }
        for (pair, rect) in zip(pairs, rects) {
            let ends = Self.visibleEnds(of: Self.polyline(pair.arrow), around: rect)
            #expect(min(ends.before, ends.after) >= EdgeRouter.minVisibleEnd, "\(pair.arrow.id): \(ends)")
            for (other, _) in zip(pairs, rects) where other.arrow.id != pair.arrow.id {
                #expect(!WhiteboardV13LayoutTests.crosses(Self.polyline(other.arrow), rect),
                        "\(other.arrow.id) runs under \(pair.arrow.id)'s label")
            }
        }
    }

    @Test("placement is deterministic: the same scene renders the same arrows")
    func placementIsDeterministic() {
        for scene in Self.fixtureScenes() { #expect(ElementMapping.render(scene) == ElementMapping.render(scene)) }
    }

    @Test("a labelled arrow runs where the unlabelled one would, so it crosses no box beside it")
    func labelledArrowStaysPut() {
        // A box sits just right of the straight arrow, where a label moved
        // off the arrow would have dragged it.
        let scene = [
            Self.node("a", "Top", frame: BoardRect(x: 200, y: 80, width: 180, height: 64)),
            Self.node("b", "Below", frame: BoardRect(x: 200, y: 260, width: 180, height: 64)),
            Self.node("c", "Beside", frame: BoardRect(x: 320, y: 170, width: 60, height: 60)),
            Self.edge("a", "b", "a fairly long label here"),
        ]
        let rendered = ElementMapping.render(scene)
        let arrow = rendered.first { $0.id == DrawPlanner.edgeID(from: "a", to: "b") }!
        #expect(!WhiteboardV13LayoutTests.crosses(Self.polyline(arrow), BoardRect(x: 320, y: 170, width: 60, height: 60)))
    }

    /// Whether every labelled path is straight where the label went in: its
    /// middle point within 0.5pt of the line through its neighbours.
    static func isStraight(_ path: [BoardPoint]) -> Bool {
        guard path.count >= 3, path.count % 2 == 1 else { return false }
        let m = path.count / 2
        let a = path[m - 1], b = path[m + 1], p = path[m]
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 0 else { return hypot(p.x - a.x, p.y - a.y) <= 0.5 }
        let distance = abs((b.x - a.x) * (a.y - p.y) - (a.x - p.x) * (b.y - a.y)) / length
        let t = ((p.x - a.x) * (b.x - a.x) + (p.y - a.y) * (b.y - a.y)) / (length * length)
        return distance <= 0.5 && t >= 0 && t <= 1
    }

    @Test("every labelled arrow is straight: its label's centre lies on the segment it was put on")
    func everyLabelledPathIsStraight() {
        for scene in Self.fixtureScenes() + [Self.insertionSortBoard()] {
            for (arrow, _) in Self.labelledArrows(ElementMapping.render(scene)) {
                #expect(Self.isStraight(Self.polyline(arrow)), "\(arrow.id): \(Self.polyline(arrow))")
            }
        }
    }

    /// Every (arrow, box) pair where a rendered arrow runs through a node or
    /// note that is not one of its own ends or an ancestor of one: the same
    /// exemption `EdgeRouter.route` makes. A note counts like any box.
    static func boxesCrossed(in scene: [CanvasObject]) -> [String] {
        let byID = Dictionary(scene.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func withAncestors(_ id: String) -> Set<String> {
            var out: Set<String> = [id]
            var cursor = byID[id]?.parentID
            while let next = cursor, out.insert(next).inserted { cursor = byID[next]?.parentID }
            return out
        }
        let boxes = scene.filter { ($0.kind == .node || $0.kind == .note) && !$0.hidden && $0.frame != .zero }
        var out: [String] = []
        for arrow in ElementMapping.render(scene) where arrow.type == "arrow" {
            guard let edge = byID[arrow.id]?.edge else { continue }
            let own = withAncestors(edge.from).union(withAncestors(edge.to))
            let path = polyline(arrow)
            for box in boxes where !own.contains(box.id) && WhiteboardV13LayoutTests.crosses(path, box.frame) {
                out.append("\(arrow.id) through \(box.id) \(path)")
            }
        }
        return out
    }

    @Test("no arrow in any fixture scene runs through a box or note that is not its own")
    func noArrowThroughAForeignBox() {
        for (index, scene) in Self.fixtureScenes().enumerated() {
            let crossed = Self.boxesCrossed(in: scene)
            #expect(crossed.isEmpty, "scene s\(index): \(crossed)")
        }
    }

    // MARK: The fixture the JS contract test reads

    static let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("web/excalidraw-island/src/fixtures/edge-labels.json")

    /// Every fixture scene's elements, side by side in one scene (ids are
    /// prefixed per scene so they stay unique).
    static func fixtureElements() -> [ElementMapping.RenderedElement] {
        fixtureScenes().enumerated().flatMap { index, scene in
            ElementMapping.render(scene).map { element in
                var element = element
                let prefix = "s\(index)/"
                element.id = prefix + element.id
                element.containerId = element.containerId.map { prefix + $0 }
                element.boundElements = element.boundElements?.map { .init(id: prefix + $0.id, type: $0.type) }
                element.startBinding = element.startBinding.map { .init(elementId: prefix + $0.elementId, focus: $0.focus, gap: $0.gap) }
                element.endBinding = element.endBinding.map { .init(elementId: prefix + $0.elementId, focus: $0.focus, gap: $0.gap) }
                return element
            }
        }
    }

    /// src/fixtures/edge-labels.json is what `fixtureElements` renders today.
    /// Re-record it with `WHITEBOARD_RECORD_FIXTURES=1 swift test --filter
    /// EdgeLabelPlacementTests`, then run `node --test src/` in the island.
    @Test("src/fixtures/edge-labels.json is up to date with the render")
    func fixtureIsUpToDate() throws {
        // One element per line: compact, and a re-record still diffs by element.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let lines = try Self.fixtureElements().map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        let data = Data(("[\n" + lines.joined(separator: ",\n") + "\n]").utf8)
        if ProcessInfo.processInfo.environment["WHITEBOARD_RECORD_FIXTURES"] == "1" {
            try FileManager.default.createDirectory(at: Self.fixtureURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try (data + Data("\n".utf8)).write(to: Self.fixtureURL)
        }
        let stored = try Data(contentsOf: Self.fixtureURL)
        let got = try #require(JSONSerialization.jsonObject(with: data) as? NSArray)
        let want = try #require(JSONSerialization.jsonObject(with: stored) as? NSArray)
        #expect(got == want, "re-record with WHITEBOARD_RECORD_FIXTURES=1")
    }
}
