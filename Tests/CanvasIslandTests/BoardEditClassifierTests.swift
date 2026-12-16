import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Whiteboard
@testable import Stage

// VOI-231 T6: each whiteboard edit the person makes is classified as a
// `Decide.ChangeKind`, from the object before the batch and after it. The
// coordinator hands the classified edits on through `onPersonEdit`.

private final class StillEditClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

/// What the page echoes back for one rendered element, colours included.
private func echo(_ rendered: ElementMapping.RenderedElement) -> IslandElement {
    IslandElement(
        id: rendered.id, type: rendered.type,
        x: rendered.x, y: rendered.y, width: rendered.width, height: rendered.height,
        text: rendered.text,
        customData: ["id": rendered.customData.id, "kind": rendered.customData.kind,
                     "author": rendered.customData.author],
        startBindingElementID: rendered.startBinding?.elementId,
        endBindingElementID: rendered.endBinding?.elementId,
        containerId: rendered.containerId,
        strokeColor: rendered.strokeColor, backgroundColor: rendered.backgroundColor)
}

@Suite("Whiteboard edits: classification (VOI-231 T6)")
struct BoardEditClassifierTests {

    static func node(_ id: String, _ label: String?, x: Double = 0, y: Double = 0, w: Double = 40,
                     h: Double = 30, parent: String? = nil) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: y, width: w, height: h), label: label,
                     author: .model, parentID: parent)
    }

    static func edge(_ id: String, _ from: String, _ to: String, label: String? = nil) -> CanvasObject {
        CanvasObject(id: id, kind: .edge, frame: .zero, author: .model,
                     edge: .init(from: from, to: to, edgeLabel: label))
    }

    static let queue = CanvasObject(id: "q", kind: .node, frame: BoardRect(x: 0, y: 0, width: 200, height: 100),
                                    label: "Queue", style: .init(shape: DrawPlanner.containerShape),
                                    author: .model)

    // MARK: - Pure classification

    @Test("a new node or edge is added; an object with no before is new")
    func added() {
        #expect(BoardEditClassifier.kinds(before: nil, after: Self.node("n", "X")) == [.added(.node)])
        #expect(BoardEditClassifier.kinds(before: nil, after: Self.edge("e", "a", "f")) == [.added(.edge)])
    }

    @Test("a deleted node or edge")
    func deleted() {
        #expect(BoardEditClassifier.deletedKind(Self.node("c", "C")) == .deleted(.node))
        #expect(BoardEditClassifier.deletedKind(Self.edge("e", "a", "c")) == .deleted(.edge))
    }

    @Test("a move of less than half the larger side is small; more is large")
    func moves() {
        let before = Self.node("c", "C", x: 100, y: 100, w: 40, h: 30)
        var nudged = before
        nudged.frame.origin.x += 10
        var far = before
        far.frame.origin.x += 300
        #expect(BoardEditClassifier.kinds(before: before, after: nudged) == [.moved(small: true)])
        #expect(BoardEditClassifier.kinds(before: before, after: far) == [.moved(small: false)])
    }

    @Test("a size change with the centre about where it was is a resize")
    func resized() {
        let before = Self.node("c", "C", x: 100, y: 100, w: 40, h: 30)
        var bigger = before
        bigger.frame = BoardRect(x: 100, y: 100, width: 80, height: 30)
        #expect(BoardEditClassifier.kinds(before: before, after: bigger) == [.resized])
    }

    @Test("a changed colour on the page is a restyle")
    func restyled() {
        let before = Self.node("c", "C")
        let was = BoardEditClassifier.Colours(stroke: "#1e1e1e", background: "transparent")
        let now = BoardEditClassifier.Colours(stroke: "#E03131", background: "transparent")
        #expect(BoardEditClassifier.kinds(before: before, after: before, previousColours: was, pageColours: now)
            == [.restyled])
        #expect(BoardEditClassifier.kinds(before: before, after: before, previousColours: was,
                                          pageColours: .init(stroke: "#1E1E1E", background: "transparent")).isEmpty)
    }

    @Test("a changed label is a rename; an edge with new ends is rewired")
    func renamedAndRewired() {
        var renamed = Self.node("b", "B2")
        renamed.frame = Self.node("b", "B").frame
        #expect(BoardEditClassifier.kinds(before: Self.node("b", "B"), after: renamed) == [.renamed])
        #expect(BoardEditClassifier.kinds(before: Self.edge("e", "a", "c"), after: Self.edge("e", "a", "d"))
            == [.rewired])
        #expect(BoardEditClassifier.kinds(before: Self.edge("e", "a", "c"), after: Self.edge("e", "a", "c", label: "x"))
            == [.renamed])
    }

    @Test("a node dropped inside a group joins it; one whose parent was cleared left it")
    func groups() {
        let before = Self.node("d", "D", x: 400, y: 400)
        var inside = before
        inside.frame.origin = BoardPoint(x: 20, y: 20)
        #expect(BoardEditClassifier.kinds(before: before, after: inside, groups: [Self.queue]) == [.movedIntoGroup])

        let member = Self.node("a", "A", x: 10, y: 30, parent: "q")
        var out = member
        out.frame.origin.x = 500
        out.parentID = nil
        #expect(BoardEditClassifier.kinds(before: member, after: out, groups: [Self.queue]) == [.movedOutOfGroup])

        var within = member
        within.frame.origin.x = 60
        #expect(BoardEditClassifier.kinds(before: member, after: within, groups: [Self.queue]) == [.moved(small: false)])
    }

    // MARK: - Through the coordinator

    @MainActor
    static func board() -> BoardCanvasCoordinator {
        let coordinator = BoardCanvasCoordinator(
            boardID: UUID(), sessionID: "sess-edit", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in }, clock: StillEditClock())
        func write(_ object: CanvasObject) -> CanvasWrite {
            CanvasWrite(op: .create(object), baseRevision: nil, author: .model)
        }
        _ = coordinator.applyModelWriteBatch([
            write(Self.node("a", "A", x: 0, y: 200)),
            write(Self.node("c", "C", x: 100, y: 200)),
            write(Self.node("f", "F", x: 300, y: 200)),
            write(Self.edge("ac", "a", "c")),
        ])
        return coordinator
    }

    @MainActor
    static func scene(_ board: BoardCanvasCoordinator) -> [IslandElement] {
        ElementMapping.render(["a", "c", "f", "ac"].compactMap { board.document[$0] }).map(echo)
    }

    @Test("an arrow the person draws from A to F is one added-edge edit, named in words")
    @MainActor
    func coordinatorAddedEdge() async throws {
        let board = Self.board()
        var got: [Decide.BoardEdit] = []
        board.onPersonEdit = { got += $0 }
        var elements = Self.scene(board)
        elements.append(IslandElement(id: "arrow-1", type: "arrow", x: 40, y: 215, width: 260, height: 0,
                                      startBindingElementID: "a", endBindingElementID: "f"))
        await board.handleIslandChange(elements: elements, appStateVersion: 1)

        #expect(got.map(\.kind) == [.added(.edge)])
        #expect(got.first?.address.surface == board.sketchIslandID)
        #expect(got.first?.words == "added an arrow from A to F")
    }

    @Test("a deleted node, a nudge and a recolour each come back with their kind")
    @MainActor
    func coordinatorDeleteNudgeRecolour() async throws {
        let board = Self.board()
        var got: [Decide.BoardEdit] = []
        board.onPersonEdit = { got += $0 }
        var elements = Self.scene(board)
        let a = try #require(elements.firstIndex { $0.id == "a" && $0.type == "rectangle" })
        elements[a].x += 5
        let f = try #require(elements.firstIndex { $0.id == "f" && $0.type == "rectangle" })
        elements[f].strokeColor = "#e03131"
        let c = try #require(elements.firstIndex { $0.id == "c" && $0.type == "rectangle" })
        elements[c].isDeleted = true
        await board.handleIslandChange(elements: elements, appStateVersion: 1)

        #expect(got.contains { $0.kind == .moved(small: true) && $0.address.part == "a" })
        #expect(got.contains { $0.kind == .restyled && $0.address.part == "f" })
        #expect(got.contains { $0.kind == .deleted(.node) && $0.address.part == "c" && $0.words == "deleted node \"C\"" })
    }

    @Test("an echo of what Canvas drew is no edit")
    @MainActor
    func echoIsNoEdit() async throws {
        let board = Self.board()
        var got: [Decide.BoardEdit] = []
        board.onPersonEdit = { got += $0 }
        await board.handleIslandChange(elements: Self.scene(board), appStateVersion: 1)
        #expect(got.isEmpty)
    }
}
