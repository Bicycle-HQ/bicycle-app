import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Whiteboard
@testable import Stage

// VOI-230 C: a walk container (a queue, a visited set) on the whiteboard and
// the person's drags. A member dragged out of its container leaves it; a
// container dragged carries its members; a deleted container frees them.

private final class StillLiftClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

/// What the page echoes back for one rendered element.
private func echo(_ rendered: ElementMapping.RenderedElement) -> IslandElement {
    IslandElement(
        id: rendered.id, type: rendered.type,
        x: rendered.x, y: rendered.y, width: rendered.width, height: rendered.height,
        text: rendered.text,
        customData: ["id": rendered.customData.id, "kind": rendered.customData.kind,
                     "author": rendered.customData.author],
        startBindingElementID: rendered.startBinding?.elementId,
        endBindingElementID: rendered.endBinding?.elementId,
        containerId: rendered.containerId)
}

@Suite("Walk containers under the person's drags (VOI-230 C)")
struct WalkContainerLiftTests {

    /// A queue container holding `a` and `b`.
    @MainActor
    private static func board() -> BoardCanvasCoordinator {
        let coordinator = BoardCanvasCoordinator(
            boardID: UUID(), sessionID: "sess-lift", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in }, clock: StillLiftClock())
        func write(_ object: CanvasObject) -> CanvasWrite {
            CanvasWrite(op: .create(object), baseRevision: nil, author: .model)
        }
        _ = coordinator.applyModelWriteBatch([
            write(CanvasObject(id: "q", kind: .node, frame: BoardRect(x: 0, y: 0, width: 200, height: 100),
                               label: "Queue", style: .init(shape: DrawPlanner.containerShape), author: .model)),
            write(CanvasObject(id: "a", kind: .node, frame: BoardRect(x: 10, y: 30, width: 40, height: 30),
                               label: "A", author: .model, parentID: "q")),
            write(CanvasObject(id: "b", kind: .node, frame: BoardRect(x: 60, y: 30, width: 40, height: 30),
                               label: "B", author: .model, parentID: "q")),
        ])
        return coordinator
    }

    @MainActor
    private static func scene(_ board: BoardCanvasCoordinator) -> [IslandElement] {
        ElementMapping.render(["q", "a", "b"].compactMap { board.document[$0] }).map(echo)
    }

    @Test("a member dragged clear of its container loses its parent; one dragged within keeps it")
    @MainActor
    func draggedOutMemberLeaves() async throws {
        let board = Self.board()
        #expect(board.document["a"]?.parentID == "q")
        var elements = Self.scene(board)
        let a = try #require(elements.firstIndex { $0.id == "a" && $0.type == "rectangle" })
        elements[a].x = 500
        let b = try #require(elements.firstIndex { $0.id == "b" && $0.type == "rectangle" })
        elements[b].x = 70
        await board.handleIslandChange(elements: elements, appStateVersion: 1)

        #expect(board.document["a"]?.frame.origin.x == 500)
        #expect(board.document["a"]?.parentID == nil)
        #expect(board.document["b"]?.parentID == "q")
    }

    @Test("a dragged container carries its members by the same distance")
    @MainActor
    func draggedContainerCarriesMembers() async throws {
        let board = Self.board()
        var elements = Self.scene(board)
        let q = try #require(elements.firstIndex { $0.id == "q" && $0.type == "rectangle" })
        elements[q].x += 100
        elements[q].y += 50
        await board.handleIslandChange(elements: elements, appStateVersion: 1)

        #expect(board.document["q"]?.frame.origin == BoardPoint(x: 100, y: 50))
        #expect(board.document["a"]?.frame.origin == BoardPoint(x: 110, y: 80))
        #expect(board.document["b"]?.frame.origin == BoardPoint(x: 160, y: 80))
        #expect(board.document["a"]?.parentID == "q")
        #expect(board.document["b"]?.parentID == "q")
    }

    @Test("deleting a container clears its members' parent and keeps the members")
    @MainActor
    func deletedContainerFreesMembers() async throws {
        let board = Self.board()
        var elements = Self.scene(board)
        let q = try #require(elements.firstIndex { $0.id == "q" && $0.type == "rectangle" })
        elements[q].isDeleted = true
        await board.handleIslandChange(elements: elements, appStateVersion: 1)

        #expect(board.document["q"] == nil)
        #expect(board.document["a"] != nil)
        #expect(board.document["a"]?.parentID == nil)
        #expect(board.document["b"]?.parentID == nil)
    }
}
