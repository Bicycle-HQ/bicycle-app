import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import CanvasAssembly

// VOI-230 C: the board snapshot `Decide.plan` reads, and the staging that
// runs a plan's view and walk actions on a real board coordinator.

private final class StillClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

/// A Flow diagram inside an island, between a header and a paragraph.
private let overviewDocument = """
root = Card([h, flow, t])
h = CardHeader("BFS", "How breadth-first search visits nodes")
flow = Flow([n1, n2], [e1], "BFS order")
n1 = FlowNode("n1", "Start", "")
n2 = FlowNode("n2", "Neighbour", "")
e1 = FlowEdge("n1", "n2", "")
t = Prose("A queue holds the frontier.", [])
"""

@MainActor
private func makeBoard() -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, UUID) {
    let boardID = UUID()
    let coordinator = BoardCanvasCoordinator(
        boardID: boardID, sessionID: "sess-c", events: [],
        appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in }, clock: StillClock())
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    return (coordinator, registry, boardID)
}

@MainActor
private func mint(_ board: BoardCanvasCoordinator, _ id: String, title: String, text: String = overviewDocument) {
    _ = board.mintIsland(
        id: id, type: "openui", title: title,
        document: IslandDocument(text: text, status: .complete, source: .authored(jobID: UUID(), model: "m")),
        parentIslandID: nil)
}

private func plan(_ intent: Decide.Intent, actions: [Decide.Action] = [], walk: Walk? = nil,
                  version: Int = 1) -> Decide.TurnPlan {
    Decide.TurnPlan(intent: intent, pieces: [], placement: .none, voiceBudget: .short, actions: actions,
                    walk: walk, source: .final, version: version, actor: .localPerson)
}

// MARK: - The snapshot

@Suite("Board snapshot for Decide (VOI-230 C)")
struct AppBoardStateTests {

    @Test("a Learn companion snapshot keeps its minted subject when the board starts another example")
    @MainActor
    func companionSubjectSurvivesTheNativeSnapshotBoundary() async throws {
        let (board, registry, boardID) = makeBoard()
        let skills = PresentationSkillRegistry.shared
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills")
        skills.loadAtLaunch(builtInRoot: root,
                            home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let learn = try #require(skills.skill("learn"))
        let form = try #require(ExampleForm.parse([
            "things": [["id": "one", "label": "One"]],
            "holders": [["id": "active", "label": "Active", "holds": ["one"]]],
            "steps": [["title": "Remove", "do": [["op": "take", "thing": "one"]]]]
        ]))
        let record = try #require(form.lowered().record)
        let islandID = "companion-" + UUID().uuidString
        mint(board, islandID, title: "The example's explanation")
        skills.setBoardContext(learn, plan: nil, board: boardID)
        skills.rememberIsland(islandID, skill: learn.id, board: boardID)
        skills.notePackWalk(skill: learn.id, subject: "Original bounded collection", board: boardID)
        let requested = try #require(skills.packWalk(board: boardID))
        skills.notePackExample(record, requested: requested, board: boardID, surface: "sketch")
        let provider = AppBoardStateProvider(boardID: boardID, registry: registry, walks: WalkStore())
        let unbound = await provider.boardState()
        #expect(unbound.skillIsland?.subject == nil)
        skills.rememberCompanionExample(record, island: islandID, board: boardID)
        let bound = await provider.boardState()
        #expect(bound.skillIsland?.subject == "Original bounded collection")
        #expect(skills.companionSubject(island: islandID, skill: learn.id, board: UUID()) == nil)
        skills.notePackWalk(skill: learn.id, subject: "Another collection", board: boardID)
        let next = try #require(skills.packWalk(board: boardID))
        skills.notePackExample(record, requested: next, board: boardID, surface: "sketch")
        skills.rememberCompanionExample(record, island: islandID, board: boardID)
        let later = await provider.boardState()
        #expect(later.skillIsland?.subject == "Original bounded collection")
        #expect(later.packWalk?.subject == "Another collection")
    }

    @Test("a Flow block inside an island is a place with its label, beside the island itself")
    @MainActor
    func flowBlockIsAPlace() async throws {
        let (board, registry, boardID) = makeBoard()
        mint(board, "overview", title: "BFS overview")
        let state = await AppBoardStateProvider(boardID: boardID, registry: registry, walks: WalkStore())
            .boardState()

        let island = try #require(state.places.first { $0.address == Address(surface: "overview") })
        #expect(island.kind == .island)
        #expect(island.label == "BFS overview")
        let flow = try #require(state.places.first { $0.address == Address(surface: "overview", part: "flow") })
        #expect(flow.kind == .block)
        #expect(flow.label.contains("BFS order"))
        #expect(flow.label.contains("diagram"), "the person says 'the diagram'; got \(flow.label)")
        #expect(Set(state.places.map(\.key)).count == state.places.count, "keys are unique")
    }

    @Test("the subject island is the island the last voice turn wrote, with its blocks in order")
    @MainActor
    func subjectIslandAndBlocks() async {
        let (board, registry, boardID) = makeBoard()
        mint(board, "older", title: "Older")
        mint(board, "overview", title: "BFS overview")
        board.contextMirror.voiceTurnWrote("overview")
        let state = await AppBoardStateProvider(boardID: boardID, registry: registry, walks: WalkStore())
            .boardState()
        #expect(state.subjectIsland == "overview")
        #expect(state.subjectBlocks == [Address(surface: "overview", part: "flow"),
                                        Address(surface: "overview", part: "t")])
    }

    @Test("the island in view comes from the camera, and its places come first")
    @MainActor
    func islandInView() async {
        let (board, registry, boardID) = makeBoard()
        mint(board, "older", title: "Older")
        mint(board, "overview", title: "BFS overview")
        board.canvas.show(Address(surface: "overview"))
        let state = await AppBoardStateProvider(boardID: boardID, registry: registry, walks: WalkStore())
            .boardState()
        #expect(state.islandInView == "overview")
        #expect(state.places.first?.address == Address(surface: "overview"))
        #expect(state.places.count <= AppBoardStateProvider.maxPlaces)
        #expect(state.caret == nil, "no editable block reports a caret yet")
    }

    @Test("whiteboard elements are places on the whiteboard surface, by element id")
    @MainActor
    func whiteboardElements() async throws {
        let (board, registry, boardID) = makeBoard()
        _ = board.applyModelWriteBatch([CanvasWrite(op: .create(CanvasObject(
            id: "queue", kind: .node, frame: BoardRect(x: 0, y: 0, width: 80, height: 40),
            label: "Queue", author: .model)), baseRevision: nil, author: .model)])
        let state = await AppBoardStateProvider(boardID: boardID, registry: registry, walks: WalkStore())
            .boardState()
        let element = try #require(state.places.first { $0.address.part == "queue" })
        #expect(element.kind == .whiteboardElement)
        #expect(element.address.surface == board.sketchIslandID)
        #expect(element.label.contains("Queue"))
    }

    @Test("open tasks carry the working islands their runs wrote; closed and other boards' are left out")
    func openTaskAnchors() {
        let boardID = UUID()
        let runID = UUID(), otherRunID = UUID()
        let scope = ConversationScope.board(id: boardID, sessionID: "s")
        let open = WorkTask(id: UUID(), brief: "check the queue", runs: [runID], scope: scope, verb: .claude,
                            cwd: "/r")
        let done = WorkTask(id: UUID(), brief: "done", runs: [otherRunID], state: .done, scope: scope,
                            verb: .claude, cwd: "/r")
        let elsewhere = WorkTask(id: UUID(), brief: "elsewhere", runs: [],
                                 scope: .board(id: UUID(), sessionID: "s"), verb: .claude, cwd: "/r")
        let run = WorkRun(id: runID, brief: "check the queue", cwd: "/r", parentSessionID: "p",
                                        verb: .claude, scope: scope, startedAt: Date(), state: .running,
                                        finishedAt: nil)
        let island = "working-\(runID.uuidString.lowercased())"
        let tasks = AppBoardStateProvider.openTasks([open, done, elsewhere], runs: [run], boardID: boardID,
                                                    islandsOnBoard: [island])
        #expect(tasks.map(\.id) == [open.id])
        #expect(tasks.first?.anchors == [Address(surface: island)])
        #expect(tasks.first?.brief == "check the queue")
        #expect(tasks.first?.key.isEmpty == false)
    }

    @Test("the open tasks reach the snapshot, and a paused walk with its paused step is visible")
    @MainActor
    func tasksAndPausedWalkReachTheSnapshot() async {
        let (board, registry, boardID) = makeBoard()
        mint(board, "overview", title: "BFS overview")
        let walks = WalkStore()
        let root = Address(surface: "overview")
        let steps = [Address(surface: "overview", part: "flow"), Address(surface: "overview", part: "t")]
        await walks.push(Walk(root: root, steps: steps, autoplay: true), for: .localPerson)
        await walks.goto(1, root: root, for: .localPerson)
        await walks.pause(atLastFullyPlayed: nil, chunkSteps: [1], root: root, for: .localPerson)
        let task = Decide.BoardState.OpenTask(id: UUID(), key: "task-1", brief: "b",
                                              anchors: [Address(surface: "overview")])
        let state = await AppBoardStateProvider(boardID: boardID, registry: registry, walks: walks,
                                                openTasks: { _ in [task] }).boardState()
        #expect(state.openTasks == [task])
        let walk = state.lastShownWalk(for: .localPerson)
        #expect(walk?.isPaused == true)
        #expect(walk?.pausedAt == 0)
        #expect(state.pendingOffer == nil)
    }
}

// MARK: - Staging

@Suite("Plan staging on a board (VOI-230 C)")
struct AppPlanStagingTests {

    @Test("show of an island block moves the view and returns the show; nothing is amended or captured")
    @MainActor
    func showBlockMovesTheViewOnly() async {
        let (board, registry, boardID) = makeBoard()
        mint(board, "overview", title: "BFS overview")
        mint(board, "other", title: "Other")
        board.canvas.capture("other")
        let before = board.document["overview"]?.island?.document?.text
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: WalkStore())
        let block = Address(surface: "overview", part: "flow")

        let ran = await staging.stage(plan(.show(block), actions: [.show(block)]))

        #expect(ran == [.show(block)])
        #expect(board.canvas.islandInViewID == "overview", "the clicked island let the camera go")
        #expect(board.canvas.shownIslandID == "overview")
        #expect(board.canvas.focusedIslandID == nil, "a show never takes input")
        #expect(board.document["overview"]?.island?.document?.text == before, "a show never amends")
    }

    @Test("show of an island, block or element that is not on the board returns nothing")
    @MainActor
    func missingAddressRunsNothing() async {
        let (board, registry, boardID) = makeBoard()
        mint(board, "overview", title: "BFS overview")
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: WalkStore())
        for address in [Address(surface: "gone"), Address(surface: "overview", part: "nope"),
                        Address(surface: board.sketchIslandID, part: "not-drawn")] {
            #expect(await staging.stage(plan(.show(address), actions: [.show(address)])) == [])
        }
        #expect(board.canvas.islandInViewID == nil)
    }

    @Test("a new walk is pushed, and next, back, goto and resume move its cursor and return the step shown")
    @MainActor
    func walkControls() async {
        let (board, registry, boardID) = makeBoard()
        mint(board, "overview", title: "BFS overview")
        let walks = WalkStore()
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: walks)
        let root = Address(surface: "overview")
        let flow = Address(surface: "overview", part: "flow"), prose = Address(surface: "overview", part: "t")
        let walk = Walk(root: root, steps: [flow, prose])

        #expect(await staging.stage(plan(.control(.next, root: root), actions: [.show(flow)], walk: walk))
                == [.show(flow)])
        #expect(await walks.walk(root: root, for: .localPerson)?.cursor == 0)
        #expect(board.canvas.islandInViewID == "overview")

        #expect(await staging.stage(plan(.control(.next, root: nil))) == [.show(prose)])
        #expect(await staging.stage(plan(.control(.back, root: root))) == [.show(flow)])
        #expect(await staging.stage(plan(.control(.goto(1), root: root))) == [.show(prose)])
        #expect(await walks.walk(root: root, for: .localPerson)?.cursor == 1)

        // A barge-in during step 1's narration: paused at step 0.
        await walks.pause(atLastFullyPlayed: nil, chunkSteps: [1], root: root, for: .localPerson)
        #expect(await staging.stage(plan(.control(.resume, root: root))) == [.show(prose)])
        let resumed = await walks.walk(root: root, for: .localPerson)
        #expect(resumed?.cursor == 1)
        #expect(resumed?.isPaused == false)
    }

    @Test("a revision of the same plan does not move the walk a second time")
    @MainActor
    func revisionIsNotStagedTwice() async {
        let (board, registry, boardID) = makeBoard()
        mint(board, "overview", title: "BFS overview")
        let walks = WalkStore()
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: walks)
        let root = Address(surface: "overview")
        let flow = Address(surface: "overview", part: "flow"), prose = Address(surface: "overview", part: "t")
        await walks.push(Walk(root: root, steps: [flow, prose], cursor: 0), for: .localPerson)

        #expect(await staging.stage(plan(.control(.next, root: root), version: 1)) == [.show(prose)])
        #expect(await staging.stage(plan(.control(.next, root: root), version: 2)) == [.show(prose)])
        #expect(await walks.walk(root: root, for: .localPerson)?.cursor == 1)
    }
}

// MARK: - Camera

@Suite("A show the person asked for (VOI-230 C)")
struct ShowRequestedTests {

    @Test("a full-screen island leaves full screen and the asked-for island is revealed, without capture")
    @MainActor
    func fullScreenGivesWay() {
        let (board, _, _) = makeBoard()
        mint(board, "overview", title: "BFS overview")
        mint(board, "other", title: "Other")
        board.canvas.viewportSize = BoardSize(width: 800, height: 600)
        board.canvas.present("other")
        #expect(board.canvas.showRequested(Address(surface: "overview", part: "flow")))
        #expect(board.canvas.presentedIslandID == nil)
        #expect(board.canvas.focusedIslandID == nil)
        #expect(board.canvas.islandInViewID == "overview")
    }

    @Test("a background show still leaves a clicked island holding the camera")
    @MainActor
    func backgroundShowKeepsTheHold() {
        let (board, _, _) = makeBoard()
        mint(board, "overview", title: "BFS overview")
        mint(board, "other", title: "Other")
        board.canvas.capture("other")
        board.canvas.show(Address(surface: "overview", part: "flow"))
        #expect(board.canvas.focusedIslandID == "other")
        #expect(board.canvas.islandInViewID == "other")
    }
}
