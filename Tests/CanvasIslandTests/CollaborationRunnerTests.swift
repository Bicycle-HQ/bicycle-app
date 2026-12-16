import CoreGraphics
import Foundation
import Testing
import CanvasAssembly
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Whiteboard
@testable import Compose
@testable import Stage

/// Round 1, T13: the collaboration model's answers are parsed, validated
/// against the board, fixed up once, and drawn with the author
/// "collaboration".
@Suite("CollaborationRunner")
struct CollaborationRunnerTests {

    /// Answers in order; records every call's messages.
    final class ScriptedModel: CollaborationModel, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String]
        private var recorded: [[ConversationMessage]] = []

        init(_ answers: [String]) { self.answers = answers }

        var calls: [[ConversationMessage]] { lock.lock(); defer { lock.unlock() }; return recorded }

        func answer(system: String, messages: [ConversationMessage]) async throws -> String {
            next(messages)
        }

        private func next(_ messages: [ConversationMessage]) -> String {
            lock.withLock {
                recorded.append(messages)
                return answers.isEmpty ? "[]" : answers.removeFirst()
            }
        }
    }

    final class JournalLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [JournalEvent] = []
        func append(_ event: JournalEvent) { lock.lock(); stored.append(event); lock.unlock() }
        var events: [JournalEvent] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    final class LineLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    /// The board of worked example (b): Send upload → Fail → Retry → Send,
    /// drawn by the person, and Show error, drawn by the collaboration model
    /// earlier.
    @MainActor
    static func exampleBoard() -> (CanvasCoordinatorRegistry, UUID, BoardCanvasCoordinator, JournalLog) {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        let log = JournalLog()
        let c = BoardCanvasCoordinator(boardID: id, sessionID: "s", events: [],
                                       appendEvent: { log.append($0) },
                                       narrationSink: { _ in }, sendToPage: { _, _ in })
        registry.register(c, for: id)
        func node(_ id: String, _ label: String, x: Double, author: CanvasObject.Author = .user) -> CanvasObject {
            CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: 0, width: 160, height: 60), label: label,
                         author: author)
        }
        func edge(_ id: String, _ from: String, _ to: String) -> CanvasObject {
            CanvasObject(id: id, kind: .edge, frame: .zero, author: .user, edge: .init(from: from, to: to))
        }
        let user: [CanvasObject] = [
            node("send", "Send upload", x: 0), node("fail", "Fail", x: 220), node("retry", "Retry", x: 440),
            edge("e1", "send", "fail"), edge("e2", "fail", "retry"), edge("e3", "retry", "send"),
        ]
        c.applyModelWriteBatch(user.map { CanvasWrite(op: .create($0), baseRevision: nil, author: .user) })
        c.applyModelWriteBatch([CanvasWrite(op: .create(node("err", "Show error", x: 660, author: .model)),
                                            baseRevision: nil, author: .model, journalAuthor: "collaboration")])
        return (registry, id, c, log)
    }

    @MainActor
    static func input(_ c: BoardCanvasCoordinator, log: JournalLog) -> CollaborationInput {
        let objects = Array(c.document.objects.values)
        let provenance = BoardContextBuilder.provenance(fromJournal: log.events)
        let moved = ChangeLog.Event(who: .user, what: .moved, objectID: "retry", label: "Retry", at: Date(),
                                    relatedLabel: "Fail")
        let record = BoardContextBuilder(sources: .init(objects: { objects }, provenance: { provenance },
                                                        changes: { [moved] })).build()
        return CollaborationInput(
            request: PresentationRequest(place: .whiteboardCollaborate, question: "Does this order make sense now?",
                                         spokenGist: "The order is right, but it retries forever."),
            view: BoardContextViews.collaborationView(record),
            decisionIDs: CollaborationBoard.decisionIDs(in: objects))
    }

    static let exampleB = """
    [
      {"op":"delete","id":"e2"},
      {"op":"create_node","id":"tries","label":"3 tries?","kind":"decision"},
      {"op":"connect","from":"fail","to":"tries"},
      {"op":"connect","from":"tries","to":"retry","condition":"fewer than 3"},
      {"op":"connect","from":"tries","to":"err","condition":"3 reached"},
      {"op":"annotate","id":"tries","text":"Suggested. The real retry limit is not in the facts."}
    ]
    """

    /// A note used as an edge's source: the v57 turn-8 mistake.
    static let noteAsEdgeSource = """
    [
      {"op":"create_node","id":"n1","label":"Retries forever","kind":"note","parent":"fail"},
      {"op":"connect","from":"n1","to":"retry"}
    ]
    """

    @Test("worked example (b): a decision is added between Fail and Retry, authored collaboration")
    @MainActor
    func exampleBDrawsTheDecision() async {
        let (registry, id, c, log) = Self.exampleBoard()
        let baseline = log.events.count
        let model = ScriptedModel([Self.exampleB])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let outcome = await CollaborationRunner(model: model, drawer: drawer).run(Self.input(c, log: log))

        guard case let .drawn(drawn, attempts) = outcome else {
            Issue.record("expected drawn, got \(outcome)"); return
        }
        #expect(drawn.wrote)
        #expect(attempts == 1)
        // The person's nodes stay; their Fail → Retry edge is replaced.
        #expect(c.document["send"]?.label == "Send upload")
        #expect(c.document["e2"] == nil)
        let tries = c.document["tries"]
        #expect(tries?.kind == .node)
        #expect(tries?.style.shape == "diamond")
        #expect(ElementMapping.render([tries!]).first?.type == "diamond")
        #expect(c.document["edge:fail->tries"] != nil)
        #expect(c.document["edge:tries->retry"]?.edge?.edgeLabel == "fewer than 3")
        #expect(c.document["edge:tries->err"]?.edge?.edgeLabel == "3 reached")
        // The model annotated its own guess, so no second "unverified" note.
        let notes = c.document.objects.values.filter { $0.kind == .note && $0.parentID == "tries" }
        #expect(notes.map(\.label) == ["Suggested. The real retry limit is not in the facts."])

        let written = Array(log.events.dropFirst(baseline))
        let authors = Set(written.compactMap { event -> String? in
            switch event.kind {
            case let .canvasObjectCreated(p), let .canvasObjectUpdated(p), let .canvasObjectDeleted(p): p.author
            default: nil
            }
        })
        #expect(!written.isEmpty)
        #expect(authors == ["collaboration"])
        let provenance = BoardContextBuilder.provenance(fromJournal: log.events)
        #expect(provenance["tries"]?.author == .collaboration)
        #expect(provenance["edge:tries->retry"]?.author == .collaboration)
        #expect(provenance["send"]?.author == .user)

        // The model was told the board, its authors and the person's change.
        let message = model.calls.first?.first?.text ?? ""
        #expect(message.contains("You moved Retry after Fail."))
        #expect(message.contains("\"author\" : \"collaboration\""))
    }

    @Test("an invalid first answer gets one fix-up round, and the valid answer is drawn")
    @MainActor
    func fixUpRound() async {
        let (registry, id, c, log) = Self.exampleBoard()
        let model = ScriptedModel([Self.noteAsEdgeSource, Self.exampleB])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let outcome = await CollaborationRunner(model: model, drawer: drawer).run(Self.input(c, log: log))

        guard case let .drawn(_, attempts) = outcome else { Issue.record("expected drawn, got \(outcome)"); return }
        #expect(attempts == 2)
        #expect(model.calls.count == 2)
        let second = model.calls.last ?? []
        #expect(second.count == 3)
        #expect(second.dropLast().last?.role == .assistant)
        let fixUp = second.last?.text ?? ""
        #expect(fixUp.hasPrefix("Errors in your last drawing, fix them and answer again: "))
        #expect(fixUp.contains("uses the note \"n1\" as an endpoint"))
        #expect(c.document["tries"] != nil)
        #expect(c.document["n1"] == nil)
    }

    @Test("two invalid answers draw nothing")
    @MainActor
    func twoInvalidAnswers() async {
        let (registry, id, c, log) = Self.exampleBoard()
        let before = c.document.objects
        let baseline = log.events.count
        let model = ScriptedModel([Self.noteAsEdgeSource, Self.noteAsEdgeSource])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let outcome = await CollaborationRunner(model: model, drawer: drawer).run(Self.input(c, log: log))

        guard case let .rejected(errors) = outcome else { Issue.record("expected rejected, got \(outcome)"); return }
        #expect(errors.contains { $0.contains("uses the note \"n1\" as an endpoint") })
        #expect(model.calls.count == 2)
        #expect(c.document.objects == before)
        #expect(log.events.count == baseline)
    }

    @Test("update relabels, delete removes an edge by id, and a node with no source is marked unverified")
    @MainActor
    func updateDeleteAndUnverified() async {
        let (registry, id, c, log) = Self.exampleBoard()
        let answer = """
        [
          {"op":"update","id":"fail","label":"Upload fails"},
          {"op":"delete","id":"e3"},
          {"op":"create_node","id":"giveUp","label":"Give up","kind":"end"},
          {"op":"connect","from":"retry","to":"giveUp"}
        ]
        """
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let outcome = await CollaborationRunner(model: ScriptedModel([answer]), drawer: drawer)
            .run(Self.input(c, log: log))

        guard case .drawn = outcome else { Issue.record("expected drawn, got \(outcome)"); return }
        #expect(c.document["fail"]?.label == "Upload fails")
        #expect(c.document["e3"] == nil)
        #expect(c.document["giveUp"]?.style.shape == nil)
        let notes = c.document.objects.values.filter { $0.kind == .note && $0.parentID == "giveUp" }
        #expect(notes.isEmpty, "no \"unverified\" box; the node carries the marker")
        #expect(c.document["giveUp"]?.style.marker == DrawPlanner.unverifiedMarker)
    }

    // MARK: - Round 2, F2: v59 "help me understand these changes visually"

    /// 81 characters, the length v59's collaboration model was rejected for.
    static let longLabel = "Image pasting is refused because the voice model cannot read images in this route"

    @Test("an 81-character label is shortened at a word and drawn, with its full text as a note")
    @MainActor
    func longLabelIsShortenedNotRejected() async {
        #expect(Self.longLabel.count == 81)
        let (registry, id, c, log) = Self.exampleBoard()
        let answer = """
        [
          {"op":"create_node","id":"refusal","label":"  \(Self.longLabel)  ","kind":"action","source":"F1"},
          {"op":"connect","from":"fail","to":"refusal"}
        ]
        """
        let model = ScriptedModel([answer])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let outcome = await CollaborationRunner(model: model, drawer: drawer).run(Self.input(c, log: log))

        guard case let .drawn(_, attempts) = outcome else { Issue.record("expected drawn, got \(outcome)"); return }
        #expect(attempts == 1)
        #expect(model.calls.count == 1)
        let label = c.document["refusal"]?.label ?? ""
        #expect(label == "Image pasting is refused because the voice model cannot…")
        #expect(label.count <= DrawValidator.maxLabelLength)
        let notes = c.document.objects.values.filter { $0.kind == .note && $0.parentID == "refusal" }
        #expect(notes.map(\.label) == [Self.longLabel])
    }

    @Test("after the fix-up, an annotate naming an unknown id is dropped and the rest is drawn")
    @MainActor
    func unknownIDIsDroppedAfterFixUp() async {
        let (registry, id, c, log) = Self.exampleBoard()
        let answer = """
        [
          {"op":"create_node","id":"paste","label":"Paste arrives","kind":"action","source":"F1"},
          {"op":"connect","from":"paste","to":"send"},
          {"op":"annotate","id":"paste-entry","text":"Where the paste lands."}
        ]
        """
        let lines = LineLog()
        let model = ScriptedModel([answer, answer])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let outcome = await CollaborationRunner(model: model, drawer: drawer, trace: { _ in },
                                                speak: { lines.append($0) }).run(Self.input(c, log: log))

        guard case let .drawn(_, attempts) = outcome else { Issue.record("expected drawn, got \(outcome)"); return }
        #expect(attempts == 2)
        #expect(c.document["paste"]?.label == "Paste arrives")
        #expect(c.document["edge:paste->send"] != nil)
        #expect(!c.document.objects.values.contains { $0.label == "Where the paste lands." })
        #expect(lines.lines.isEmpty)
    }

    @Test("the board section and the fix-up message both list the board's ids with their labels")
    @MainActor
    func fixUpListsValidIDs() async {
        let (registry, id, c, log) = Self.exampleBoard()
        let bad = """
        [{"op":"annotate","id":"paste-entry","text":"Where the paste lands."}]
        """
        let model = ScriptedModel([bad, "[]"])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        _ = await CollaborationRunner(model: model, drawer: drawer).run(Self.input(c, log: log))

        let first = model.calls.first?.first?.text ?? ""
        for entry in ["send: Send upload", "fail: Fail", "retry: Retry", "err: Show error", "e1: edge send -> fail"] {
            #expect(first.contains("\"\(entry)\""), "board section lacks \(entry)")
        }
        let fixUp = model.calls.last?.last?.text ?? ""
        #expect(fixUp.contains("annotate names an unknown id \"paste-entry\"."))
        for entry in ["send: Send upload", "err: Show error", "e3: edge retry -> send"] {
            #expect(fixUp.contains(entry), "fix-up lacks \(entry)")
        }
    }

    @Test("when nothing can be drawn, the whiteboard line is requested exactly once")
    @MainActor
    func nothingDrawnSpeaksOnce() async {
        let (registry, id, c, log) = Self.exampleBoard()
        let lines = LineLog()
        let model = ScriptedModel([Self.noteAsEdgeSource, Self.noteAsEdgeSource])
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let outcome = await CollaborationRunner(model: model, drawer: drawer, trace: { _ in },
                                                speak: { lines.append($0) }).run(Self.input(c, log: log))

        guard case .rejected = outcome else { Issue.record("expected rejected, got \(outcome)"); return }
        #expect(lines.lines == ["I couldn't put that on the whiteboard; here's the idea in words."])
        #expect(CollaborationRunner.nothingDrawnLine == lines.lines.first)
    }

    @Test("parses every op kind, including an edge delete, and names malformed ones")
    func parsesEveryOp() {
        let answer = """
        ```json
        [
          {"op":"create_node","id":"a","label":"Paste arrives","kind":"action","source":"F1"},
          {"op":"create_node","id":"d","label":"Image?","kind":"decision"},
          {"op":"create_node","id":"x","label":"Never read","kind":"end"},
          {"op":"create_node","id":"n","label":"Only when Talk is on","kind":"note","parent":"x","source":"F4"},
          {"op":"connect","from":"a","to":"d"},
          {"op":"connect","from":"d","to":"x","condition":"image"},
          {"op":"annotate","id":"d","text":"Suggested."},
          {"op":"update","id":"a","label":"Paste"},
          {"op":"delete","id":"e2"},
          {"op":"create_node","id":"bad","label":"Bad","kind":"circle"},
          {"op":"create_node","id":"orphanNote","label":"No parent","kind":"note"},
          {"op":"connect","from":"a"},
          {"op":"explode","id":"a"}
        ]
        ```
        """
        let parsed = CollaborationOp.parse(answer)
        #expect(parsed.ops == [
            .createNode(id: "a", label: "Paste arrives", kind: .action, parent: nil, source: "F1"),
            .createNode(id: "d", label: "Image?", kind: .decision, parent: nil, source: nil),
            .createNode(id: "x", label: "Never read", kind: .end, parent: nil, source: nil),
            .createNode(id: "n", label: "Only when Talk is on", kind: .note, parent: "x", source: "F4"),
            .connect(from: "a", to: "d", condition: nil),
            .connect(from: "d", to: "x", condition: "image"),
            .annotate(id: "d", text: "Suggested."),
            .update(id: "a", label: "Paste"),
            .delete(id: "e2"),
        ])
        #expect(parsed.errors == [
            "Operation 10 has the unknown kind \"circle\"; use action, decision, end, container or note.",
            "The note \"orphanNote\" needs a parent node.",
            "Operation 12 (connect) needs to.",
            "Operation 13 has the unknown op \"explode\".",
        ])
        #expect(CollaborationOp.parse("I would add a retry limit.").errors
            == ["Your answer was not a JSON array of operations."])

        let board = CollaborationBoard(
            nodes: [DiagramNode(id: "fail", label: "Fail"), DiagramNode(id: "retry", label: "Retry")],
            edges: [.init(id: "e2", from: "fail", to: "retry")])
        let edgeDelete = CollaborationPlan.validate([.delete(id: "e2"), .update(id: "ghost", label: "G")], on: board)
        // Deleting the only edge strands both of its nodes, which the
        // board did not do before the edit.
        #expect(edgeDelete.errors == [
            "update names an unknown id \"ghost\".",
            "\"fail\" has no edge; connect it to the diagram or remove it.",
            "\"retry\" has no edge; connect it to the diagram or remove it.",
        ])
        let ops = CollaborationPlan.drawOperations(
            [.delete(id: "e2"), .createNode(id: "t", label: "3 tries?", kind: .decision, parent: nil, source: nil),
             .connect(from: "t", to: "retry", condition: "fewer than 3")], board: board)
        #expect(ops == [
            DrawOperation(op: "delete", id: "e2"),
            DrawOperation(op: "create_node", id: "t", label: "3 tries?", kind: "decision"),
            DrawOperation(op: "connect", label: "fewer than 3", from: "t", to: "retry"),
            DrawOperation(op: "restyle", id: "t", style: "unverified"),
        ])
    }

    // MARK: - VOI-229 S6: reserved ids

    @Test("S6: the turn carries reserved ids only when the voice reserved some; the prompt holds rule 11")
    @MainActor
    func reservedIDs() throws {
        let (_, _, c, log) = Self.exampleBoard()
        let plain = CollaborationPrompt.userMessage(Self.input(c, log: log))
        #expect(!plain.contains("\"reserved\""))

        var input = Self.input(c, log: log)
        input.request = PresentationRequest(
            place: .whiteboardCollaborate, question: input.request.question, spokenGist: input.request.spokenGist,
            reservedParts: [ReservedPart(id: "queue", words: "the queue holds every request")])
        let message = CollaborationPrompt.userMessage(input)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any])
        #expect(object["reserved"] as? [String] == ["queue: the queue holds every request"])

        #expect(CollaborationPrompt.system.contains("11. reserved: ids the voice already pointed at while "
            + "speaking, each with the words it said. When you draw the thing those words name, give it exactly "
            + "that id.\n"))
        #expect(CollaborationPrompt.system.contains("9. To refer to an existing object, use an id from `ids`. "
            + "Any other id you name must be created in the same answer. Use a reserved id only for the node "
            + "its words name. New ids must not clash with `ids`."))
        #expect(!CollaborationPrompt.system.contains("a reserved id included"))
        #expect(CollaborationPrompt.system.contains("New ids are short, of letters, digits and underscores only."))
    }
}

/// VOI-230: a Walk step on the whiteboard moves, restyles and relabels what
/// is already there, by id, as one change.
extension CollaborationRunnerTests {
    final class SceneLog: @unchecked Sendable {
        private let lock = NSLock()
        private var pushes = 0
        func record(_ message: IslandOutbound) {
            if case .updateScene = message { lock.lock(); pushes += 1; lock.unlock() }
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return pushes }
    }

    /// A → B with an empty queue box below them, drawn by the model earlier.
    @MainActor
    static func walkBoard(_ scenes: SceneLog) -> (CanvasCoordinatorRegistry, UUID, BoardCanvasCoordinator) {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        let c = BoardCanvasCoordinator(boardID: id, sessionID: "s", events: [], appendEvent: { _ in },
                                       narrationSink: { _ in }, sendToPage: { _, message in scenes.record(message) })
        registry.register(c, for: id)
        var queue = CanvasObject(id: "queue", kind: .node, frame: BoardRect(x: 0, y: 300, width: 240, height: 140),
                                 label: "Queue", author: .model)
        queue.style.shape = DrawPlanner.containerShape
        let objects = [
            CanvasObject(id: "a", kind: .node, frame: BoardRect(x: 0, y: 0, width: 160, height: 60), label: "A", author: .model),
            CanvasObject(id: "b", kind: .node, frame: BoardRect(x: 300, y: 0, width: 160, height: 60), label: "B", author: .model),
            CanvasObject(id: "edge:a->b", kind: .edge, frame: .zero, author: .model, edge: .init(from: "a", to: "b")),
            queue,
        ]
        c.applyModelWriteBatch(objects.map { CanvasWrite(op: .create($0), baseRevision: nil, author: .model) })
        c.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        return (registry, id, c)
    }

    @MainActor
    static func walkInput(_ c: BoardCanvasCoordinator) -> CollaborationInput {
        let objects = Array(c.document.objects.values)
        let record = BoardContextBuilder(sources: .init(objects: { objects }, provenance: { [:] })).build()
        return CollaborationInput(
            request: PresentationRequest(place: .whiteboardCollaborate, question: "Next step",
                                         spokenGist: "B goes into the queue and A is visited."),
            view: BoardContextViews.collaborationView(record),
            decisionIDs: CollaborationBoard.decisionIDs(in: objects),
            containerIDs: CollaborationBoard.containerIDs(in: objects))
    }

    static let walkStep = """
    [
      {"op":"move","id":"b","into":"queue"},
      {"op":"restyle","id":"a","style":"visited"},
      {"op":"update","id":"queue","label":"Queue: B"}
    ]
    """

    @Test("parse reads move (into, next_to, below, x/y) and restyle; a bad style or a missing target is an error")
    func parsesMoveAndRestyle() {
        let parsed = CollaborationOp.parse("""
        [
          {"op":"move","id":"b","into":"queue"},
          {"op":"move","id":"b","next_to":"a"},
          {"op":"move","id":"b","below":"a"},
          {"op":"move","id":"b","x":120,"y":40},
          {"op":"restyle","id":"a","style":"current"},
          {"op":"restyle","id":"a","style":"sparkly"},
          {"op":"move","id":"b"}
        ]
        """)
        #expect(parsed.ops == [
            .move(id: "b", to: .into("queue")),
            .move(id: "b", to: .nextTo("a")),
            .move(id: "b", to: .below("a")),
            .move(id: "b", to: .point(x: 120, y: 40)),
            .restyle(id: "a", style: .current),
        ])
        #expect(parsed.errors.count == 2)
    }

    @Test("validation: moves into a non-container or of an unknown id are errors; a container needs no edge")
    func validatesMoves() {
        let board = CollaborationBoard(nodes: [
            DiagramNode(id: "a", label: "A"), DiagramNode(id: "b", label: "B"),
            DiagramNode(id: "queue", label: "Queue", kind: .container),
        ], edges: [.init(id: "edge:a->b", from: "a", to: "b")])
        #expect(CollaborationPlan.validate([.move(id: "b", to: .into("queue")),
                                            .restyle(id: "a", style: .visited)], on: board).errors.isEmpty)
        #expect(CollaborationPlan.validate([.createNode(id: "seen", label: "Visited", kind: .container,
                                                        parent: nil, source: "F1"),
                                            .move(id: "a", to: .into("seen"))], on: board).errors.isEmpty)
        #expect(CollaborationPlan.validate([.move(id: "b", to: .into("a"))], on: board).errors.count == 1)
        #expect(CollaborationPlan.validate([.move(id: "ghost", to: .point(x: 0, y: 0))], on: board).errors.count == 1)
        #expect(CollaborationPlan.validate([.restyle(id: "ghost", style: .visited)], on: board).errors.count == 1)
        let (kept, dropped) = CollaborationPlan.droppingUnknownIDs([
            .move(id: "b", to: .into("a")), .restyle(id: "ghost", style: .visited),
            .move(id: "b", to: .into("queue")),
        ], on: board)
        #expect(kept == [.move(id: "b", to: .into("queue"))])
        #expect(dropped.count == 2)
    }

    @Test("a walk step moves, restyles and relabels by id as one scene push, creating nothing")
    @MainActor
    func walkStepIsOnePatch() async {
        let scenes = SceneLog()
        let (registry, id, c) = Self.walkBoard(scenes)
        let idsBefore = Set(c.document.objects.keys)
        let pushesBefore = scenes.count
        let drawer = CanvasDrawer(registry: registry, boardID: id, journalAuthor: CollaborationRunner.journalAuthor)
        let outcome = await CollaborationRunner(model: ScriptedModel([Self.walkStep]), drawer: drawer)
            .run(Self.walkInput(c))
        guard case let .drawn(drawn, attempts) = outcome else { Issue.record("expected drawn, got \(outcome)"); return }
        #expect(drawn.wrote); #expect(attempts == 1)
        #expect(Set(c.document.objects.keys) == idsBefore, "no element created, none renamed")
        #expect(c.document["queue"]!.frame.contains(c.document["b"]!.frame))
        #expect(c.document["a"]?.style.stroke == WalkStyle.visited.stroke)
        #expect(c.document["queue"]?.label == "Queue: B")
        #expect(c.document["edge:a->b"]?.edge == .init(from: "a", to: "b"))
        #expect(scenes.count - pushesBefore == 1)
    }

    @Test("the collaboration prompt teaches move, restyle and the walk styles")
    func promptTeachesWalkOps() {
        let system = CollaborationPrompt.system
        #expect(system.contains("\"op\":\"move\""))
        #expect(system.contains("\"op\":\"restyle\""))
        #expect(system.contains("container"))
        for style in WalkStyle.allCases { #expect(system.contains(style.rawValue)) }
    }
}

extension CollaborationRunnerTests {
    @Test("the user message shows container members in slot order and each node's walk state")
    func userMessageShowsWalkState() throws {
        var queue = CanvasObject(id: "queue", kind: .node, frame: BoardRect(x: 0, y: 300, width: 460, height: 140),
                                 label: "Queue", author: .model)
        queue.style.shape = DrawPlanner.containerShape
        var a = CanvasObject(id: "a", kind: .node, frame: BoardRect(x: 0, y: 0, width: 160, height: 60), label: "A",
                             author: .model)
        a.style.stroke = WalkStyle.visited.stroke
        // C arrived first, so it is the front, though "b" sorts first by id.
        let c = CanvasObject(id: "c", kind: .node, frame: BoardRect(x: 24, y: 330, width: 160, height: 60), label: "C",
                             author: .model, parentID: "queue")
        var b = CanvasObject(id: "b", kind: .node, frame: BoardRect(x: 196, y: 330, width: 160, height: 60), label: "B",
                             author: .model, parentID: "queue")
        b.style.stroke = WalkStyle.queued.stroke
        let objects = [queue, a, b, c]
        let record = BoardContextBuilder(sources: .init(objects: { objects }, provenance: { [:] })).build()
        let input = CollaborationInput(
            request: PresentationRequest(place: .whiteboardCollaborate, question: "Next step", spokenGist: "Dequeue."),
            view: BoardContextViews.collaborationView(record),
            decisionIDs: CollaborationBoard.decisionIDs(in: objects),
            containerIDs: CollaborationBoard.containerIDs(in: objects),
            walk: WhiteboardWalk(objects: objects))
        let text = CollaborationPrompt.userMessage(input)
        let message = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let board = try #require(message["board"] as? [[String: Any]])
        func entry(_ id: String) -> [String: Any]? { board.first { $0["id"] as? String == id } }
        #expect(entry("queue")?["holds"] as? [String] == ["c", "b"])
        #expect(entry("queue")?["kind"] as? String == "container")
        #expect(entry("b")?["in"] as? String == "queue")
        #expect(entry("b")?["state"] as? String == "queued")
        #expect(entry("a")?["state"] as? String == "visited")
        #expect(entry("c")?["state"] == nil)
        #expect(CollaborationPrompt.system.contains("holds"))
    }
}
