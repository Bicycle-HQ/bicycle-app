import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Whiteboard
@testable import Stage

// VOI-230 C fix round: revisions of a turn's plan, the walk a plan carries,
// dictation, and a container dragged together with its members.

private final class QuietClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

private let document = """
root = Card([h, flow, t])
h = CardHeader("BFS", "How breadth-first search visits nodes")
flow = Flow([n1], [], "BFS order")
n1 = FlowNode("n1", "Start", "")
t = Prose("A queue holds the frontier.", [])
"""

@MainActor
private func board() -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, UUID) {
    let boardID = UUID()
    let coordinator = BoardCanvasCoordinator(
        boardID: boardID, sessionID: "sess-fix", events: [],
        appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in }, clock: QuietClock())
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    return (coordinator, registry, boardID)
}

@MainActor
private func mintIsland(_ board: BoardCanvasCoordinator, _ id: String) {
    _ = board.mintIsland(
        id: id, type: "openui", title: id,
        document: IslandDocument(text: document, status: .complete, source: .authored(jobID: UUID(), model: "m")),
        parentIslandID: nil)
}

private func turnPlan(_ intent: Decide.Intent, actions: [Decide.Action] = [], walk: Walk? = nil,
                      version: Int) -> Decide.TurnPlan {
    Decide.TurnPlan(intent: intent, pieces: [], placement: .none, voiceBudget: .short, actions: actions,
                    walk: walk, source: .final, version: version, actor: .localPerson)
}

@Suite("Plan staging fix round (VOI-230 C)")
struct BoardStagingFixRoundTests {

    @Test("a revision retries a show that did nothing the first time")
    @MainActor
    func revisionRetriesAFailedShow() async {
        let (coordinator, registry, boardID) = board()
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: WalkStore())
        let block = Address(surface: "late", part: "flow")
        #expect(await staging.stage(turnPlan(.show(block), actions: [.show(block)], version: 1)) == [])
        mintIsland(coordinator, "late")
        #expect(await staging.stage(turnPlan(.show(block), actions: [.show(block)], version: 2)) == [.show(block)])
    }

    @Test("a revision back to a control already run (A, B, A) does not run it again")
    @MainActor
    func revisionBackToAnEarlierControlDoesNotRerun() async {
        let (coordinator, registry, boardID) = board()
        mintIsland(coordinator, "overview")
        let walks = WalkStore()
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: walks)
        let root = Address(surface: "overview")
        let flow = Address(surface: "overview", part: "flow"), prose = Address(surface: "overview", part: "t")
        await walks.push(Walk(root: root, steps: [flow, prose], cursor: 0), for: .localPerson)

        #expect(await staging.stage(turnPlan(.control(.next, root: root), version: 1)) == [.show(prose)])
        #expect(await staging.stage(turnPlan(.control(.back, root: root), version: 2)) == [.show(flow)])
        #expect(await staging.stage(turnPlan(.control(.next, root: root), version: 3)) == [.show(prose)])
        #expect(await walks.walk(root: root, for: .localPerson)?.cursor == 0, "the third version ran nothing")
    }

    @Test("a later version carrying the same walk does not push it again over its cursor")
    @MainActor
    func sameWalkIsNotPushedAgain() async {
        let (coordinator, registry, boardID) = board()
        mintIsland(coordinator, "overview")
        let walks = WalkStore()
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: walks)
        let root = Address(surface: "overview")
        let walk = Walk(root: root, steps: [Address(surface: "overview", part: "flow"),
                                            Address(surface: "overview", part: "t")])
        _ = await staging.stage(turnPlan(.control(.next, root: root), walk: walk, version: 1))
        #expect(await walks.walk(root: root, for: .localPerson)?.cursor == 0)
        _ = await staging.stage(turnPlan(.answer, walk: walk, version: 2))
        #expect(await walks.walk(root: root, for: .localPerson)?.cursor == 0)
    }

    @Test("a dictation writes nothing while no block takes typing")
    @MainActor
    func dictationWritesNothing() async {
        let (coordinator, registry, boardID) = board()
        mintIsland(coordinator, "overview")
        let before = coordinator.document["overview"]?.island?.document?.text
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: WalkStore())
        let block = Address(surface: "overview", part: "t")
        #expect(await staging.stage(turnPlan(.edit(block, .dictate), version: 1)) == [])
        #expect(coordinator.document["overview"]?.island?.document?.text == before)
    }
}

@Suite("Walk container dragged with its members (VOI-230 C)")
struct WalkContainerTogetherTests {

    @Test("a container dragged together with its members moves each member once")
    @MainActor
    func containerAndMembersMoveOnce() async throws {
        let (coordinator, _, _) = board()
        func write(_ object: CanvasObject) -> CanvasWrite {
            CanvasWrite(op: .create(object), baseRevision: nil, author: .model)
        }
        _ = coordinator.applyModelWriteBatch([
            write(CanvasObject(id: "q", kind: .node, frame: BoardRect(x: 0, y: 0, width: 200, height: 100),
                               label: "Queue", style: .init(shape: DrawPlanner.containerShape), author: .model)),
            write(CanvasObject(id: "a", kind: .node, frame: BoardRect(x: 10, y: 30, width: 40, height: 30),
                               label: "A", author: .model, parentID: "q")),
        ])
        var elements = ElementMapping.render(["q", "a"].compactMap { coordinator.document[$0] }).map { rendered in
            IslandElement(
                id: rendered.id, type: rendered.type, x: rendered.x, y: rendered.y,
                width: rendered.width, height: rendered.height, text: rendered.text,
                customData: ["id": rendered.customData.id, "kind": rendered.customData.kind,
                             "author": rendered.customData.author],
                startBindingElementID: rendered.startBinding?.elementId,
                endBindingElementID: rendered.endBinding?.elementId, containerId: rendered.containerId)
        }
        for index in elements.indices where elements[index].type == "rectangle" { elements[index].x += 100 }
        await coordinator.handleIslandChange(elements: elements, appStateVersion: 1)
        #expect(coordinator.document["q"]?.frame.origin.x == 100)
        #expect(coordinator.document["a"]?.frame.origin.x == 110, "moved by the person, not carried again")
    }
}
