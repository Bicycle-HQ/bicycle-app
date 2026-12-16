import CoreGraphics
import Foundation
import Testing
import CanvasAssembly
@testable import Base
@testable import Runtime
@testable import Whiteboard
@testable import Compose
@testable import Stage

/// VOI-230: a process answer is a drawing plus an ordered step script. The
/// steps are parsed and checked in order against the board as it will be
/// after the steps before them, and each plays as one batch.
@Suite("WalkScript")
struct WalkScriptTests {

    /// Breadth-first search over A → B, A → C, B → D, with a queue and a
    /// visited box. Step 3 names a ghost next to a real move, step 4 names
    /// only ghosts.
    static let bfsAnswer = """
    Here is the walk.
    ```json
    {
      "ops": [
        {"op":"create_node","id":"a","label":"A","source":"F1"},
        {"op":"create_node","id":"b","label":"B","source":"F1"},
        {"op":"create_node","id":"c","label":"C","source":"F1"},
        {"op":"create_node","id":"d","label":"D","source":"F1"},
        {"op":"connect","from":"a","to":"b"},
        {"op":"connect","from":"a","to":"c"},
        {"op":"connect","from":"b","to":"d"},
        {"op":"create_node","id":"queue","label":"Queue","kind":"container"},
        {"op":"create_node","id":"seen","label":"Visited","kind":"container"}
      ],
      "steps": [
        {"say":"Start at ⟨hl:a⟩.", "ops":[{"op":"restyle","id":"a","style":"current"}]},
        {"say":"⟨hl:b⟩ and ⟨hl:c⟩ join the ⟨hl:queue⟩.", "ops":[
          {"op":"add_token","id":"t_b","for":"b","into":"queue"},
          {"op":"add_token","id":"t_c","for":"c","into":"queue"},
          {"op":"restyle","id":"b","style":"queued"},
          {"op":"restyle","id":"c","style":"queued"},
          {"op":"add_token","id":"t_a","for":"a","into":"seen"},
          {"op":"restyle","id":"a","style":"visited"}
        ]},
        {"say":"Take ⟨hl:b⟩ from the front.", "ops":[
          {"op":"move","id":"ghost","into":"queue"},
          {"op":"move","id":"b","below":"a"},
          {"op":"restyle","id":"b","style":"current"}
        ]},
        {"say":"Nothing real here.", "ops":[{"op":"restyle","id":"ghost","style":"visited"}]},
        {"say":"⟨hl:d⟩ joins the back of the ⟨hl:queue⟩.", "ops":[
          {"op":"add_token","id":"t_d","for":"d","into":"queue"},
          {"op":"restyle","id":"d","style":"queued"}
        ]}
      ]
    }
    ```
    """

    @Test("a BFS answer parses into the drawing and its steps; step ops are checked in order")
    func parsesBFS() throws {
        let parsed = WalkScript.parseAnswer(Self.bfsAnswer)
        #expect(parsed.errors.isEmpty)
        #expect(parsed.ops.count == 9)
        let drafts = try #require(parsed.steps)
        #expect(drafts.count == 5)

        let board = CollaborationPlan.simulated(parsed.ops, on: CollaborationBoard()).after
        let script = WalkScript.build(drafts, drawingID: "island-main", after: board)
        #expect(script.drawingID == "island-main")
        #expect(script.steps.map(\.key) == ["s1", "s2", "s3", "s4"])
        // b's token goes into the queue after the drawing created it: valid.
        // (Walk tokens, 54219470: a node with edges never moves into a place;
        // its token does.)
        #expect(script.steps[1].ops.contains(.addToken(id: "t_b", for: "b", into: "queue", label: nil)))
        // The ghost is dropped from step 3; its real moves stay.
        #expect(script.steps[2].ops == [.move(id: "b", to: .below("a")), .restyle(id: "b", style: .current)])
        // Step 4, only ghosts, is gone; the D step is the fourth.
        // Hand run v13: a marker with no words after it gets its label.
        #expect(script.steps[3].narration == "⟨hl:d⟩ joins the back of the ⟨hl:queue⟩ Queue.")
        #expect(script.steps[3].address == Address(surface: "island-main", part: "d"))
        #expect(!script.problems.isEmpty)
        #expect(script.walk.steps == script.steps.map(\.address))
        #expect(script.walk.root == Address(surface: "island-main"))
    }

    @Test("cues for ids that will not exist yet are stripped; empty steps are dropped; the cap holds")
    func stripsCuesDropsEmptyAndCaps() {
        let board = CollaborationBoard(nodes: [DiagramNode(id: "a", label: "A")])
        let drafts: [WalkScript.Draft] = [
            .init(narration: "⟨hl:a⟩ points at ⟨hl:e⟩, which is not drawn yet⟨hold⟩.",
                  ops: [.restyle(id: "a", style: .current)]),
            .init(narration: "Now ⟨hl:e⟩ is here.",
                  ops: [.createNode(id: "e", label: "E", kind: .action, parent: nil, source: "F1"),
                        .connect(from: "a", to: "e", condition: nil)]),
            .init(narration: "", ops: []),
        ]
        let script = WalkScript.build(drafts, drawingID: "w", after: board)
        #expect(script.steps.count == 2)
        #expect(script.steps[0].narration == "⟨hl:a⟩ points at, which is not drawn yet.")
        // The parser writes a kept marker glued to the word after it, as the spec does.
        #expect(script.steps[1].narration == "Now ⟨hl:e⟩is here.")

        let many = (1...15).map { index in
            WalkScript.Draft(narration: "Step \(index).", ops: [.restyle(id: "a", style: index % 2 == 0 ? .visited : .current)])
        }
        let capped = WalkScript.build(many, drawingID: "w", after: board)
        #expect(capped.steps.count == WalkScript.maxSteps)
        #expect(capped.steps.last?.key == "s12")
        #expect(capped.problems.contains { $0.contains("12") })
    }

    @Test("steps applied in order through the batch path: one scene push each, FIFO queue, visited state")
    @MainActor
    func appliesStepsInOrder() async throws {
        let scenes = CollaborationRunnerTests.SceneLog()
        let (registry, id, c) = CollaborationRunnerTests.walkBoard(scenes)
        let answer = """
        {"ops":[
          {"op":"create_node","id":"c","label":"C","source":"F1"},
          {"op":"connect","from":"a","to":"c"},
          {"op":"create_node","id":"seen","label":"Visited","kind":"container"}
        ],
        "steps":[
          {"say":"⟨hl:b⟩ joins the ⟨hl:queue⟩.","ops":[{"op":"move","id":"b","into":"queue"},{"op":"restyle","id":"b","style":"queued"}]},
          {"say":"⟨hl:c⟩ joins behind it.","ops":[{"op":"move","id":"c","into":"queue"},{"op":"restyle","id":"c","style":"queued"}]},
          {"say":"⟨hl:a⟩ is done.","ops":[{"op":"move","id":"a","into":"seen"},{"op":"restyle","id":"a","style":"visited"}]},
          {"say":"⟨hl:b⟩ leaves the front.","ops":[{"op":"move","id":"b","below":"seen"},{"op":"restyle","id":"b","style":"current"}]}
        ]}
        """
        var input = CollaborationRunnerTests.walkInput(c)
        input.stepwise = true
        input.drawingID = "island-main"
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let result = await CollaborationRunner(model: CollaborationRunnerTests.ScriptedModel([answer]), drawer: drawer)
            .runWithScript(input)
        guard case let .drawn(drawn, _) = result.outcome, drawn.wrote else {
            Issue.record("expected drawn, got \(result.outcome)"); return
        }
        let script = try #require(result.script)
        #expect(script.steps.count == 4)
        #expect(c.document["c"] != nil, "the drawing is on the board before any step plays")
        #expect(c.document["b"]?.parentID == nil, "no step has played yet")

        let playbacks = script.playbacks(using: drawer, live: Self.live(c))
        #expect(playbacks.map(\.narration) == script.steps.map(\.narration))
        func walk() -> WhiteboardWalk { WhiteboardWalk(objects: Array(c.document.objects.values)) }

        var pushes = scenes.count
        #expect(await playbacks[0].apply())
        #expect(scenes.count - pushes == 1); pushes = scenes.count
        #expect(await playbacks[1].apply())
        #expect(scenes.count - pushes == 1); pushes = scenes.count
        #expect(walk().holds["queue"] == ["b", "c"])
        #expect(walk().states["c"] == .queued)
        #expect(await playbacks[2].apply())
        #expect(scenes.count - pushes == 1); pushes = scenes.count
        #expect(walk().holds["seen"] == ["a"])
        #expect(walk().states["a"] == .visited)
        #expect(await playbacks[3].apply())
        #expect(scenes.count - pushes == 1)
        #expect(walk().holds["queue"] == ["c"], "the front left first")
        #expect(walk().states["b"] == .current)
    }

    @Test("the pure step plan is the batch the drawer would apply")
    @MainActor
    func planIsPure() {
        let scenes = CollaborationRunnerTests.SceneLog()
        let (_, _, c) = CollaborationRunnerTests.walkBoard(scenes)
        let board = CollaborationBoard(nodes: [DiagramNode(id: "a", label: "A"), DiagramNode(id: "b", label: "B"),
                                               DiagramNode(id: "queue", label: "Queue", kind: .container)],
                                       edges: [.init(id: "edge:a->b", from: "a", to: "b")])
        let script = WalkScript.build([.init(narration: "⟨hl:b⟩ waits.", ops: [.move(id: "b", to: .into("queue"))])],
                                      drawingID: "island-main", after: board)
        let plan = WalkScript.plan(script.steps[0], in: c.document, layout: LayeredLayout())
        #expect(plan.created == 0)
        #expect(!plan.writes.isEmpty)
        #expect(plan.skipped.isEmpty)
    }

    @Test("the collaboration model reads what the voice model was given this turn")
    @MainActor
    func collaborationReadsVoiceContext() {
        let (_, _, c) = CollaborationRunnerTests.walkBoard(CollaborationRunnerTests.SceneLog())
        var input = CollaborationRunnerTests.walkInput(c)
        input.request = PresentationRequest(place: .whiteboardCollaborate, question: "Next step",
                                            spokenGist: "B goes in.",
                                            voiceContext: "RECENT WORK: the queue was renamed.")
        #expect(CollaborationPrompt.userMessage(input).contains("RECENT WORK: the queue was renamed."))
    }

    @Test("a non-process request keeps the prompt and the parse it had: no steps")
    @MainActor
    func nonProcessUnchanged() async {
        let scenes = CollaborationRunnerTests.SceneLog()
        let (registry, id, c) = CollaborationRunnerTests.walkBoard(scenes)
        let input = CollaborationRunnerTests.walkInput(c)
        #expect(!input.stepwise)
        #expect(CollaborationPrompt.system(for: input) == CollaborationPrompt.system)
        #expect(!CollaborationPrompt.userMessage(input).contains("\"steps\""))

        var stepwise = input
        stepwise.stepwise = true
        stepwise.requestedSteps = 5
        let system = CollaborationPrompt.system(for: stepwise)
        #expect(system.hasPrefix(CollaborationPrompt.system))
        #expect(system.contains("\"steps\""))
        #expect(CollaborationPrompt.userMessage(stepwise).contains("\"steps\""))

        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let result = await CollaborationRunner(
            model: CollaborationRunnerTests.ScriptedModel([CollaborationRunnerTests.walkStep]), drawer: drawer)
            .runWithScript(input)
        #expect(result.script == nil)
        guard case .drawn = result.outcome else { Issue.record("expected drawn, got \(result.outcome)"); return }
    }
}

/// Fix round on 97b8a8b2: the person lock, replay from a reset, drift, the
/// fix-up on a process turn, and tolerant parsing.
extension WalkScriptTests {
    /// The live document of `c`, as the presenter reads it.
    @MainActor
    static func live(_ c: BoardCanvasCoordinator) -> @Sendable () async -> CanvasDocument? {
        { await MainActor.run { c.document } }
    }

    /// The walk of `appliesStepsInOrder`: C and a visited box drawn, then
    /// B and C queued, A visited, B dequeued.
    static let queueWalk = """
    {"ops":[
      {"op":"create_node","id":"c","label":"C","source":"F1"},
      {"op":"connect","from":"a","to":"c"},
      {"op":"create_node","id":"seen","label":"Visited","kind":"container"}
    ],
    "steps":[
      {"say":"⟨hl:b⟩ joins the ⟨hl:queue⟩.","ops":[{"op":"move","id":"b","into":"queue"},{"op":"restyle","id":"b","style":"queued"},{"op":"update","id":"queue","label":"Queue: B"}]},
      {"say":"⟨hl:c⟩ joins behind it.","ops":[{"op":"move","id":"c","into":"queue"},{"op":"restyle","id":"c","style":"queued"}]},
      {"say":"⟨hl:a⟩ is done.","ops":[{"op":"move","id":"a","into":"seen"},{"op":"restyle","id":"a","style":"visited"}]},
      {"say":"⟨hl:b⟩ leaves the front.","ops":[{"op":"move","id":"b","below":"seen"},{"op":"restyle","id":"b","style":"current"},{"op":"create_node","id":"d","label":"D"},{"op":"connect","from":"b","to":"d"}]}
    ]}
    """

    @Test("a step never moves what the person drew: the move is dropped, said, and later steps see it unmoved")
    func personLock() {
        let board = CollaborationBoard(nodes: [
            DiagramNode(id: "a", label: "A"), DiagramNode(id: "user-x1", label: "X"),
            DiagramNode(id: "queue", label: "Queue", kind: .container),
        ], edges: [.init(id: "edge:a->user-x1", from: "a", to: "user-x1")])
        let script = WalkScript.build([
            .init(narration: "X joins the ⟨hl:queue⟩.", ops: [.move(id: "user-x1", to: .into("queue")),
                                                         .restyle(id: "a", style: .current)]),
            .init(narration: "⟨hl:a⟩ joins the queue.", ops: [.move(id: "a", to: .into("queue"))]),
        ], drawingID: "w", after: board)
        #expect(script.steps.map(\.ops) == [[.restyle(id: "a", style: .current)], [.move(id: "a", to: .into("queue"))]])
        #expect(script.problems.contains { $0.contains("user-x1") })
        let after = CollaborationPlan.simulated([.move(id: "user-x1", to: .into("queue"))], on: board).after
        #expect(after.nodes.first { $0.id == "user-x1" }?.parent == nil)
    }

    @Test("replay: the reset puts the end state back to the start, then the steps play again")
    @MainActor
    func replayFromReset() async throws {
        let scenes = CollaborationRunnerTests.SceneLog()
        let (registry, id, c) = CollaborationRunnerTests.walkBoard(scenes)
        var input = CollaborationRunnerTests.walkInput(c)
        input.stepwise = true
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let model = CollaborationRunnerTests.ScriptedModel([Self.queueWalk])
        let store = WalkScriptStore()
        let runner = CollaborationRunner(model: model, drawer: drawer, liveDocument: Self.live(c), scripts: store)
        let script = try #require(await runner.runWithScript(input).script)
        #expect(!script.reset.isEmpty)
        func walk() -> WhiteboardWalk { WhiteboardWalk(objects: Array(c.document.objects.values)) }
        let start = walk()
        let startFrameA = c.document["a"]!.frame

        for playback in script.playbacks(using: drawer, live: Self.live(c)) { #expect(await playback.apply()) }
        #expect(c.document["d"] != nil)
        #expect(walk().holds["seen"] == ["a"])

        #expect(await script.resetPlayback(using: drawer, live: Self.live(c)).apply())
        #expect(walk() == start, "every container empty, every state normal again")
        #expect(c.document["d"] == nil, "the node a step created is gone")
        #expect(c.document["queue"]?.label == "Queue")
        #expect(c.document["a"]?.frame.origin == startFrameA.origin)

        for playback in script.playbacks(using: drawer, live: Self.live(c)) { #expect(await playback.apply()) }
        #expect(walk().holds["queue"] == ["c"])
        #expect(walk().states["a"] == .visited)

        // "Animate it" again: the stored script, no model call.
        var again = input
        again.startOver = true
        let calls = model.calls.count
        let replay = await runner.runWithScript(again)
        #expect(model.calls.count == calls)
        #expect(replay.script == script)
    }

    @Test("a step's apply says false when the board drifted: the person deleted a node it moves")
    @MainActor
    func applyReportsDrift() async throws {
        let scenes = CollaborationRunnerTests.SceneLog()
        let (registry, id, c) = CollaborationRunnerTests.walkBoard(scenes)
        let board = CollaborationBoard(nodes: [DiagramNode(id: "a", label: "A"), DiagramNode(id: "b", label: "B"),
                                               DiagramNode(id: "queue", label: "Queue", kind: .container)],
                                       edges: [.init(id: "edge:a->b", from: "a", to: "b")])
        let script = WalkScript.build([
            .init(narration: "⟨hl:b⟩ waits.", ops: [.move(id: "b", to: .into("queue")), .restyle(id: "a", style: .current)]),
            .init(narration: "That is the whole search.", ops: []),
        ], drawingID: "island-main", after: board)
        #expect(script.steps.count == 2)
        let b = try #require(c.document["b"])
        c.applyModelWriteBatch([CanvasWrite(op: .delete(id: b.id), baseRevision: b.revision, author: .user)])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let playbacks = script.playbacks(using: drawer, live: Self.live(c))
        #expect(await playbacks[0].apply() == false)
        #expect(c.document["a"]?.style.stroke == WalkStyle.current.stroke, "what still exists is applied")
        #expect(await playbacks[1].apply(), "a narration-only step applies trivially")
    }

    @Test("fix-up on a process turn restates the object; a plain-array reply keeps the first answer's steps")
    @MainActor
    func fixUpKeepsSteps() async throws {
        let scenes = CollaborationRunnerTests.SceneLog()
        let (registry, id, c) = CollaborationRunnerTests.walkBoard(scenes)
        var input = CollaborationRunnerTests.walkInput(c)
        input.stepwise = true
        let first = """
        {"ops":[{"op":"create_node","id":"c","label":"C","kind":"bogus"}],
         "steps":[{"say":"⟨hl:c⟩ joins the ⟨hl:queue⟩.","ops":[{"op":"move","id":"c","into":"queue"}]}]}
        """
        let second = """
        [{"op":"create_node","id":"c","label":"C","source":"F1"},{"op":"connect","from":"a","to":"c"}]
        """
        let model = CollaborationRunnerTests.ScriptedModel([first, second])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let result = await CollaborationRunner(model: model, drawer: drawer, liveDocument: Self.live(c))
            .runWithScript(input)
        guard case .drawn(_, 2) = result.outcome else { Issue.record("expected drawn on 2, got \(result.outcome)"); return }
        #expect(try #require(result.script).steps.count == 1)
        let fixUp = try #require(model.calls.last?.last?.text)
        #expect(fixUp.contains("\"steps\""))
        #expect(CollaborationPrompt.system(for: input).contains("Rule 10 does not apply"))
    }

    @Test("round 2 with no salvageable drawing still keeps valid steps over the drawing already there")
    @MainActor
    func roundTwoKeepsStepsOverExistingDrawing() async throws {
        let scenes = CollaborationRunnerTests.SceneLog()
        let (registry, id, c) = CollaborationRunnerTests.walkBoard(scenes)
        var input = CollaborationRunnerTests.walkInput(c)
        input.stepwise = true
        let bad = """
        {"ops":[{"op":"create_node","id":"c","label":"C","kind":"bogus"}],
         "steps":[{"say":"⟨hl:b⟩ joins the ⟨hl:queue⟩.","ops":[{"op":"move","id":"b","into":"queue"}]}]}
        """
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let result = await CollaborationRunner(model: CollaborationRunnerTests.ScriptedModel([bad, bad]),
                                               drawer: drawer, liveDocument: Self.live(c)).runWithScript(input)
        guard case .nothingToChange = result.outcome else { Issue.record("got \(result.outcome)"); return }
        #expect(try #require(result.script).steps.count == 1)
    }

    @Test("parse: braces in prose, a fenced block, narration-only steps, step parse errors, no unverified mid-walk")
    func tolerantParse() throws {
        let prose = """
        Sets look like {a, b} and lists like [1, 2]. {"ops":[{"op":"create_node","id":"q","label":"Queue","kind":"container"}],
        "steps":[{"say":"Nothing moves yet.","ops":[]},{"say":"Done.","ops":[{"op":"bogus"}]}]}
        """
        let parsed = WalkScript.parseAnswer(prose)
        #expect(parsed.errors.isEmpty)
        #expect(parsed.ops.count == 1)
        let drafts = try #require(parsed.steps)
        #expect(drafts.count == 2)

        let fenced = """
        Here {is} the plan [roughly]:
        ```json
        {"ops":[],"steps":[{"say":"Start.","ops":[{"op":"restyle","id":"a","style":"current"}]}]}
        ```
        """
        #expect(WalkScript.parseAnswer(fenced).steps?.count == 1)

        let board = CollaborationBoard(nodes: [DiagramNode(id: "a", label: "A")])
        let script = WalkScript.build(drafts + [
            .init(narration: "⟨hl:n⟩ appears.", ops: [.createNode(id: "n", label: "N", kind: .action, parent: nil, source: nil),
                                                   .connect(from: "a", to: "n", condition: nil)]),
        ], drawingID: "w", after: board)
        // Hand run v7: a step whose operations could not be read ("Done.")
        // is dropped, not kept as a closing line.
        #expect(script.steps.map(\.narration) == ["Nothing moves yet.", "⟨hl:n⟩ appears."])
        #expect(script.problems.contains { $0.contains("bogus") })
        let last = try #require(script.steps.last)
        #expect(!last.operations.contains { $0.text == CollaborationPlan.unverifiedNote })
    }
}
