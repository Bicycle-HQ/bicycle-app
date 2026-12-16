import CoreGraphics
import Foundation
import Testing
import CanvasAssembly
@testable import Base
@testable import Runtime
@testable import Whiteboard
@testable import Compose
@testable import Stage

/// VOI-231 T6b, the owner's worked example: a breadth-first search from A
/// was walked over A → B, A → C, C → F, so F was reached in the second
/// layer. The person adds A → F and says yes to running it again. The walk
/// must be written again from the drawing as it is now (F in the first
/// layer), not replayed from the stored script.
@Suite("Rewalk after an edit (VOI-231 T6b)")
struct RewalkAfterEditTests {

    static let key = "board#sketch"
    static let label = "breadth-first search from A"
    static let rewrite = label + "\n\nThe person added an arrow from A to F on the whiteboard."

    /// A, B, C, F and a queue; A → B, A → C, C → F drawn by the model, and
    /// A → F drawn by the person.
    @MainActor
    static func graph() -> (CanvasCoordinatorRegistry, UUID, BoardCanvasCoordinator) {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        let c = BoardCanvasCoordinator(boardID: id, sessionID: "s", events: [], appendEvent: { _ in },
                                       narrationSink: { _ in }, sendToPage: { _, _ in })
        registry.register(c, for: id)
        var queue = CanvasObject(id: "queue", kind: .node, frame: BoardRect(x: 0, y: 300, width: 240, height: 140),
                                 label: "Queue", author: .model)
        queue.style.shape = DrawPlanner.containerShape
        func node(_ id: String, x: Double, y: Double) -> CanvasObject {
            CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: y, width: 120, height: 60),
                         label: id.uppercased(), author: .model)
        }
        func edge(_ from: String, _ to: String, author: CanvasObject.Author = .model) -> CanvasObject {
            CanvasObject(id: "edge:\(from)->\(to)", kind: .edge, frame: .zero, author: author,
                         edge: .init(from: from, to: to))
        }
        let objects = [node("a", x: 0, y: 0), node("b", x: 200, y: 0), node("c", x: 200, y: 120),
                       node("f", x: 400, y: 120), edge("a", "b"), edge("a", "c"), edge("c", "f"),
                       edge("a", "f", author: .user), queue]
        c.applyModelWriteBatch(objects.map { CanvasWrite(op: .create($0), baseRevision: nil, author: .model) })
        c.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        return (registry, id, c)
    }

    /// The walk as it was first written: B and C in the first layer.
    static func oldScript() -> WalkScript {
        let board = CollaborationBoard(
            nodes: [DiagramNode(id: "a", label: "A"), DiagramNode(id: "b", label: "B"),
                    DiagramNode(id: "c", label: "C"), DiagramNode(id: "f", label: "F"),
                    DiagramNode(id: "queue", label: "Queue", kind: .container)],
            edges: [.init(id: "edge:a->b", from: "a", to: "b"), .init(id: "edge:a->c", from: "a", to: "c"),
                    .init(id: "edge:c->f", from: "c", to: "f")])
        return WalkScript.build([
            .init(narration: "⟨hl:b⟩ and ⟨hl:c⟩ join the ⟨hl:queue⟩.",
                  ops: [.move(id: "b", to: .into("queue")), .move(id: "c", to: .into("queue"))]),
            .init(narration: "⟨hl:f⟩ joins from C.", ops: [.move(id: "f", to: .into("queue"))]),
        ], drawingID: "sketch", after: board)
    }

    /// The model, reading the board with A → F on it, puts F in the first layer.
    static let newAnswer = """
    {"ops":[],"steps":[
      {"say":"⟨hl:b⟩, ⟨hl:c⟩ and ⟨hl:f⟩ join the ⟨hl:queue⟩.","ops":[
        {"op":"move","id":"b","into":"queue"},
        {"op":"move","id":"c","into":"queue"},
        {"op":"move","id":"f","into":"queue"}]},
      {"say":"F was reached in one step.","ops":[{"op":"restyle","id":"f","style":"visited"}]}
    ]}
    """

    @MainActor
    static func input(_ c: BoardCanvasCoordinator, startOver: Bool) -> CollaborationInput {
        var input = CollaborationRunnerTests.walkInput(c)
        input.request = PresentationRequest(place: .whiteboardNamed, question: rewrite, spokenGist: "")
        input.stepwise = true
        input.startOver = startOver
        input.drawingID = "sketch"
        input.scriptKey = key
        input.drawing = .edit(Address(surface: "sketch"))
        return input
    }

    @Test("the rewrite reads the edited graph and its first layer has F; the stored script is replaced")
    @MainActor
    func rewriteReadsTheEditedGraph() async throws {
        let (registry, id, c) = Self.graph()
        let store = WalkScriptStore()
        store.remember(Self.oldScript(), for: Self.key)
        let model = CollaborationRunnerTests.ScriptedModel([Self.newAnswer])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let runner = CollaborationRunner(model: model, drawer: drawer, scripts: store)

        let script = try #require(await runner.runWithScript(Self.input(c, startOver: false)).script)

        #expect(model.calls.count == 1, "the walk is written again, not replayed")
        let asked = model.calls.first?.first?.text ?? ""
        #expect(asked.contains("edge:a->f"), "the model reads the graph with the person's A → F")
        #expect(asked.contains("added an arrow from A to F"))
        let firstLayer = script.steps.first?.ops ?? []
        #expect(firstLayer.contains(.move(id: "f", to: .into("queue"))), "F is reached in the first layer")
        #expect(store.script(for: Self.key) == script)
        #expect(script.walk.label == Self.label, "the walk keeps the request's name, not the rewrite note")
    }

    @Test("a start over replays the stored script with no model call, which is why an edit needs a rewrite")
    @MainActor
    func startOverReplaysTheOldSteps() async throws {
        let (registry, id, c) = Self.graph()
        let store = WalkScriptStore()
        store.remember(Self.oldScript(), for: Self.key)
        let model = CollaborationRunnerTests.ScriptedModel([Self.newAnswer])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let script = try #require(await CollaborationRunner(model: model, drawer: drawer, scripts: store)
            .runWithScript(Self.input(c, startOver: true)).script)
        #expect(model.calls.isEmpty)
        #expect(!(script.steps.first?.ops ?? []).contains(.move(id: "f", to: .into("queue"))))
    }
}
