import Foundation
import Testing
@testable import Base
@testable import Whiteboard

@Suite("DrawPlanner")
struct DrawPlannerTests {
    static func doc(_ objects: [CanvasObject]) -> CanvasDocument {
        var d = CanvasDocument()
        for o in objects { _ = d.apply(CanvasWrite(op: .create(o), baseRevision: nil, author: o.author)) }
        return d
    }

    @Test("create_node + connect become creates with frames, author model, edges idempotent by id")
    func basicPlan() {
        let ops = [
            DrawOperation(op: "create_node", id: "auth", label: "AuthService"),
            DrawOperation(op: "create_node", id: "store", label: "Store", kind: "note"),
            DrawOperation(op: "connect", label: "writes", from: "auth", to: "store"),
        ]
        let plan = DrawPlanner.plan(ops, in: CanvasDocument(), layout: LayeredLayout())
        #expect(plan.skipped.isEmpty)
        #expect(plan.created == 2); #expect(plan.connected == 1)
        #expect(plan.writes.allSatisfy { $0.author == .model })
        let ids = plan.writes.map(\.id)
        #expect(ids == ["auth", "store", "edge:auth->store"])
        for write in plan.writes { if case let .create(o) = write.op, o.kind != .edge { #expect(o.frame != .zero) } }
        if case let .create(o) = plan.writes[1].op { #expect(o.kind == .note) }
    }

    @Test("create_node on an existing id is a label update with the current baseRevision, frame untouched")
    func recreateIsUpdate() {
        let existing = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 9, y: 9, width: 180, height: 64), label: "Old", author: .user)
        let d = Self.doc([existing])
        let plan = DrawPlanner.plan([DrawOperation(op: "create_node", id: "auth", label: "New")], in: d, layout: LayeredLayout())
        #expect(plan.updated == 1); #expect(plan.created == 0)
        guard case let .update(o) = plan.writes[0].op else { Issue.record("expected update"); return }
        #expect(o.label == "New"); #expect(o.frame == existing.frame)
        #expect(plan.writes[0].baseRevision == d["auth"]?.revision)
    }

    @Test("same id touched twice in one batch merges to a single update at the original baseRevision")
    func sameIdTwiceInOneBatchMergesToOneUpdate() {
        let existing = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 9, y: 9, width: 180, height: 64), label: "Old", author: .user)
        let d = Self.doc([existing])
        let plan = DrawPlanner.plan([
            DrawOperation(op: "create_node", id: "auth", label: "A"),
            DrawOperation(op: "create_node", id: "auth", label: "B"),
        ], in: d, layout: LayeredLayout())
        #expect(plan.writes.count == 1)
        guard case let .update(o) = plan.writes[0].op else { Issue.record("expected update"); return }
        #expect(o.label == "B")
        #expect(plan.writes[0].baseRevision == d["auth"]?.revision)
        #expect(plan.updated == 1)
    }

    @Test("connect to an unknown endpoint is skipped and named; the rest still plans")
    func unknownEndpointSkipped() {
        let ops = [
            DrawOperation(op: "create_node", id: "auth", label: "Auth"),
            DrawOperation(op: "connect", from: "auth", to: "ghost"),
        ]
        let plan = DrawPlanner.plan(ops, in: CanvasDocument(), layout: LayeredLayout())
        #expect(plan.writes.map(\.id) == ["auth"])
        #expect(plan.skipped == ["connect auth -> ghost: unknown \"ghost\""])
    }

    @Test("annotate becomes a note with parentID, placed beside its target")
    func annotateIsNote() {
        let a = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 80, y: 80, width: 180, height: 64), label: "Auth", author: .model)
        let plan = DrawPlanner.plan([DrawOperation(op: "annotate", id: "auth", text: "entry point")], in: Self.doc([a]), layout: LayeredLayout())
        guard case let .create(o) = plan.writes[0].op else { Issue.record("expected create"); return }
        #expect(o.kind == .note); #expect(o.parentID == "auth"); #expect(o.label == "entry point")
        #expect(o.frame.minX >= a.frame.maxX && o.frame.minY == a.frame.minY)
    }

    @Test("annotate note ids are stable across separately-planned batches (not per-process hashValue)")
    func annotateNoteIDIsStableAcrossPlans() {
        let a = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 80, y: 80, width: 180, height: 64), label: "Auth", author: .model)
        let plan1 = DrawPlanner.plan([DrawOperation(op: "annotate", id: "auth", text: "entry point")], in: Self.doc([a]), layout: LayeredLayout())
        let plan2 = DrawPlanner.plan([DrawOperation(op: "annotate", id: "auth", text: "entry point")], in: Self.doc([a]), layout: LayeredLayout())
        #expect(plan1.writes[0].id == plan2.writes[0].id)
    }

    @Test("a node created with a long label gets a taller frame — the wrap that needs 3+ lines grows the node before layout")
    func longLabelGrowsNodeHeightBeforeLayout() {
        let ops = [DrawOperation(op: "create_node", id: "svc", label: "Wired by VoicePipelineFactory in CanvasMac")]
        let plan = DrawPlanner.plan(ops, in: CanvasDocument(), layout: LayeredLayout())
        guard case let .create(o) = plan.writes[0].op else { Issue.record("expected create"); return }
        #expect(o.frame.height > LayoutMetrics.nodeSize.height)
    }

    @Test("a short label leaves the node at the default height")
    func shortLabelDefaultHeight() {
        let ops = [DrawOperation(op: "create_node", id: "svc", label: "Auth")]
        let plan = DrawPlanner.plan(ops, in: CanvasDocument(), layout: LayeredLayout())
        guard case let .create(o) = plan.writes[0].op else { Issue.record("expected create"); return }
        #expect(o.frame.height == LayoutMetrics.nodeSize.height)
    }

    @Test("a create_node without an id or a connect without both ends is skipped")
    func malformedOpsSkipped() {
        let plan = DrawPlanner.plan([DrawOperation(op: "create_node", label: "x"), DrawOperation(op: "connect", from: "a")],
                                    in: CanvasDocument(), layout: LayeredLayout())
        #expect(plan.writes.isEmpty)
        #expect(plan.skipped.count == 2)
    }

    // MARK: - delete / clear (VOI-43 follow-up)

    @Test("delete cascades to every edge and note that names the deleted node, but leaves the rest")
    func deleteCascadesEdgesAndNotes() {
        let auth = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64), label: "Auth", author: .model)
        let store = CanvasObject(id: "store", kind: .node, frame: BoardRect(x: 200, y: 0, width: 180, height: 64), label: "Store", author: .model)
        let edge = CanvasObject(id: "edge:auth->store", kind: .edge, frame: .zero, author: .model, edge: .init(from: "auth", to: "store"))
        let note = CanvasObject(id: "note:auth:1", kind: .note, frame: .zero, label: "entry point", author: .model, parentID: "auth")
        let d = Self.doc([auth, store, edge, note])

        let plan = DrawPlanner.plan([DrawOperation(op: "delete", id: "auth")], in: d, layout: LayeredLayout())

        #expect(plan.skipped.isEmpty)
        #expect(plan.deleted == 3, "the node plus its edge and its note")
        #expect(!plan.clearedBoard)
        let deletedIDs = Set(plan.writes.map(\.id))
        #expect(deletedIDs == ["auth", "edge:auth->store", "note:auth:1"])
        for write in plan.writes { guard case .delete = write.op else { Issue.record("expected delete, got \(write.op)"); continue } }
        #expect(!deletedIDs.contains("store"), "store was never named by the delete — it survives")
    }

    @Test("delete of an unknown id is skipped and named, like connect to an unknown endpoint")
    func deleteUnknownIDSkipped() {
        let plan = DrawPlanner.plan([DrawOperation(op: "delete", id: "ghost")], in: CanvasDocument(), layout: LayeredLayout())
        #expect(plan.writes.isEmpty)
        #expect(plan.deleted == 0)
        #expect(plan.skipped == ["delete ghost: unknown \"ghost\""])
    }

    @Test("clear removes every non-island object and leaves islands untouched")
    func clearRemovesAllNonIslandObjects() {
        let island = CanvasObject(id: "island:1", kind: .island, frame: .zero, author: .user, island: .init(minimized: false))
        let auth = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64), label: "Auth", author: .model)
        let store = CanvasObject(id: "store", kind: .node, frame: BoardRect(x: 200, y: 0, width: 180, height: 64), label: "Store", author: .model)
        let edge = CanvasObject(id: "edge:auth->store", kind: .edge, frame: .zero, author: .model, edge: .init(from: "auth", to: "store"))
        let note = CanvasObject(id: "note:auth:1", kind: .note, frame: .zero, label: "entry point", author: .model, parentID: "auth")
        let d = Self.doc([island, auth, store, edge, note])

        let plan = DrawPlanner.plan([DrawOperation(op: "clear")], in: d, layout: LayeredLayout())

        #expect(plan.deleted == 4, "auth, store, the edge, and the note — not the island")
        #expect(plan.clearedBoard)
        let deletedIDs = Set(plan.writes.map(\.id))
        #expect(deletedIDs == ["auth", "store", "edge:auth->store", "note:auth:1"])
        #expect(!deletedIDs.contains("island:1"))
    }

    @Test("clear then create in one batch yields deletes before creates — clear then draw actually clears first")
    func clearThenCreateYieldsDeletesBeforeCreates() {
        let auth = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64), label: "Auth", author: .model)
        let d = Self.doc([auth])
        let plan = DrawPlanner.plan([
            DrawOperation(op: "clear"),
            DrawOperation(op: "create_node", id: "new", label: "New"),
        ], in: d, layout: LayeredLayout())

        #expect(plan.deleted == 1); #expect(plan.created == 1)
        guard case .delete = plan.writes.first?.op else { Issue.record("expected the delete to lead the batch"); return }
        guard case let .create(o)? = plan.writes.last?.op else { Issue.record("expected the create to land last"); return }
        #expect(o.id == "new")
    }

    // MARK: - A placed parent grows (VOI-44)

    @Test("a node already on the canvas grows to hold the children it gains in this batch, keeping its top-left")
    func placedParentGrowsForItsNewChildren() throws {
        let parent = CanvasObject(id: "p", kind: .node, frame: BoardRect(x: 100, y: 100, width: 180, height: 64),
                                  label: "P", author: .model)
        let plan = DrawPlanner.plan([
            DrawOperation(op: "create_node", id: "p/a", label: "a", parent: "p"),
            DrawOperation(op: "create_node", id: "p/b", label: "b", parent: "p"),
        ], in: Self.doc([parent]), layout: LayeredLayout())

        let grown = try #require(
            plan.writes.compactMap { write -> CanvasObject? in
                guard case let .update(object) = write.op, object.id == "p" else { return nil }
                return object
            }.first,
            "the parent is re-laid out and written in the same batch as its new children"
        )
        #expect(grown.frame.origin == BoardPoint(x: 100, y: 100), "the corner the person left it at does not move")
        #expect(grown.frame.height > parent.frame.height, "it grew")
        let children = plan.writes.compactMap { write -> CanvasObject? in
            guard case let .create(object) = write.op, object.parentID == "p" else { return nil }
            return object
        }
        #expect(children.count == 2)
        for child in children { #expect(grown.frame.contains(child.frame), "the grown parent encloses its children") }
        #expect(plan.updated == 0, "growing a container is not a rename")
    }

    @Test("a placed parent that already holds its children is not rewritten — nothing grew, nothing to write")
    func placedParentWithNoNewChildrenIsNotRewritten() {
        let parent = CanvasObject(id: "p", kind: .node, frame: BoardRect(x: 100, y: 100, width: 400, height: 300),
                                  label: "P", author: .model)
        let plan = DrawPlanner.plan([
            DrawOperation(op: "create_node", id: "other", label: "Other"),
        ], in: Self.doc([parent]), layout: LayeredLayout())
        #expect(!plan.writes.contains { $0.id == "p" })
    }
}

/// VOI-176, rule 3: a follow-up on selected nodes amends them.
///
/// The prompt is what makes the model reuse the ids; this is the half that
/// has to be true when it does. A `create_node` on an id already on the
/// canvas is an UPDATE — one object, one label — and the annotate and connect
/// that come with it hang off the same node rather than off a copy of it.
/// Without this the whiteboard grows a second plan beside the first and the
/// person reads the wrong one.
@Suite("Amending a drawn plan in place (VOI-176)")
struct AmendInPlaceTests {
    @Test("relabel, annotate and connect on ids already drawn amend them, and duplicate nothing")
    func amendsRatherThanDuplicates() {
        let document = DrawPlannerTests.doc([
            CanvasObject(id: "paste", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64),
                         label: "accept images", author: .model),
            CanvasObject(id: "classify", kind: .node, frame: BoardRect(x: 0, y: 120, width: 180, height: 64),
                         label: "classify", author: .model),
        ])
        let plan = DrawPlanner.plan([
            DrawOperation(op: "create_node", id: "paste", label: "accept images and PDFs"),
            DrawOperation(op: "annotate", id: "paste", text: "PasteHandler.swift"),
            DrawOperation(op: "connect", from: "paste", to: "classify"),
        ], in: document, layout: LayeredLayout())

        #expect(plan.updated == 1, "the relabel is an update")
        #expect(plan.connected == 1)
        #expect(plan.skipped.isEmpty)
        // One create only — the annotate's note. The node itself is not
        // created a second time.
        let created = plan.writes.compactMap { write -> CanvasObject? in
            if case let .create(object) = write.op { return object }
            return nil
        }
        #expect(created.filter { $0.kind == .node }.isEmpty, "no second node for an id already drawn")
        #expect(created.contains { $0.kind == .note && $0.parentID == "paste" },
                "the detail hangs off the node that was selected")
        #expect(created.filter { $0.kind == .edge }.count == 1)
        guard let update = plan.writes.compactMap({ write -> CanvasObject? in
            if case let .update(object) = write.op { return object }
            return nil
        }).first else { Issue.record("expected an update"); return }
        #expect(update.id == "paste")
        #expect(update.label == "accept images and PDFs")
    }
}

/// VOI-176, rule 4: the whiteboard, read as a plan a brief can carry.
@Suite("DrawnPlan (VOI-176)")
struct DrawnPlanTests {
    @Test("a node with a detail and a dependency renders as one numbered line")
    func rendersOneLinePerNode() {
        let plan = DrawnPlan(nodes: [
            .init(id: "paste", label: "accept images", details: ["the paste handler"]),
            .init(id: "classify", label: "classify the image", dependsOn: ["accept images"]),
        ])
        #expect(plan.rendered() == """
            1. accept images — the paste handler; depends on: none.
            2. classify the image; depends on: accept images.
            """)
    }

    @Test("the document's nodes come out top to bottom, with annotations folded into their node")
    @MainActor
    func readsTheDocument() {
        let document = DrawPlannerTests.doc([
            CanvasObject(id: "classify", kind: .node, frame: BoardRect(x: 0, y: 200, width: 180, height: 64),
                         label: "classify the image", author: .model),
            CanvasObject(id: "paste", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64),
                         label: "accept images", author: .model),
            CanvasObject(id: "note:paste:x", kind: .note, frame: .zero, label: "the paste handler",
                         author: .model, parentID: "paste"),
            CanvasObject(id: "edge:paste->classify", kind: .edge, frame: .zero, author: .model,
                         edge: .init(from: "paste", to: "classify", edgeLabel: nil)),
        ])
        let plan = DrawnPlan(document: document)
        #expect(plan.nodes.map(\.id) == ["paste", "classify"])
        #expect(plan.nodes[0].details == ["the paste handler"])
        // Named by the label the hacker can read, not by the slug.
        #expect(plan.nodes[1].dependsOn == ["accept images"])
    }

    @Test("a rejected option drawn as a free-standing note stays a step of its own")
    @MainActor
    func keepsFreeStandingNotes() {
        let document = DrawPlannerTests.doc([
            CanvasObject(id: "paste", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64),
                         label: "accept images", author: .model),
            CanvasObject(id: "rejected", kind: .note, frame: BoardRect(x: 0, y: 300, width: 180, height: 64),
                         label: "not a new island type — too much for one paste", author: .model),
        ])
        #expect(DrawnPlan(document: document).nodes.map(\.id) == ["paste", "rejected"])
    }

    @Test("selected ids narrow the plan; nothing selected is the whole sketch")
    func narrowing() {
        let plan = DrawnPlan(nodes: [
            .init(id: "a", label: "A"), .init(id: "b", label: "B"),
        ])
        #expect(plan.narrowed(to: ["b"]).nodes.map(\.id) == ["b"])
        #expect(plan.narrowed(to: []).nodes.map(\.id) == ["a", "b"])
    }
}

/// VOI-176, rule 5: the hacker's report lands on the nodes it belongs to.
///
/// A debrief read out loud is gone by the next question. Put back on the
/// plan, node by node, it is the same drawing the person has been looking at
/// all along — now with what happened to each step written on it.
@Suite("PlanOutcome (VOI-176)")
struct PlanOutcomeTests {
    private static let plan = DrawnPlan(nodes: [
        .init(id: "paste", label: "accept images", details: ["the paste handler"]),
        .init(id: "classify", label: "classify the image", dependsOn: ["accept images"]),
        .init(id: "show", label: "show it on the island", dependsOn: ["classify the image"]),
    ])

    private static func debrief(
        changes: [LookupDebrief.Change] = [], didDo: [String] = [], verified: [String] = []
    ) -> LookupDebrief {
        LookupDebrief(background: "", goal: "", changes: changes, verified: verified, didDo: didDo)
    }

    @Test("a node the hacker echoed by id gets its file, its didDo line and its verdict")
    func annotatesByID() {
        let ops = PlanOutcome.annotations(plan: Self.plan, debrief: Self.debrief(
            changes: [.init(file: "Sources/CanvasCore/PasteHandler.swift", why: "paste: accept image data", hunk: "")],
            didDo: ["paste: added the image branch to the paste handler"],
            verified: ["PasteHandlerTests pass, including the new image case (paste)"]
        ))
        #expect(ops.count == 1)
        #expect(ops[0].op == DrawOperation.annotate)
        #expect(ops[0].id == "paste")
        let text = ops[0].text ?? ""
        #expect(text.contains("added the image branch"))
        #expect(text.contains("PasteHandler.swift"))
        #expect(text.contains("verified"))
        #expect(!text.contains("not verified"))
    }

    @Test("a node matched only by its label still gets its outcome")
    func annotatesByLabel() {
        let ops = PlanOutcome.annotations(plan: Self.plan, debrief: Self.debrief(
            didDo: ["I made it classify the image with the existing classifier"]
        ))
        #expect(ops.map(\.id) == ["classify"])
        #expect(ops[0].text?.contains("classify the image") == true)
    }

    @Test("a node nothing in the report names is left alone")
    func silentAboutUntouchedNodes() {
        let ops = PlanOutcome.annotations(plan: Self.plan, debrief: Self.debrief(
            didDo: ["paste: added the image branch"]
        ))
        #expect(ops.map(\.id) == ["paste"], "nothing is invented for the two steps the run never reached")
    }

    /// An unverified change said as though it were verified is the one thing
    /// a report on a plan must never do.
    @Test("a change no verified line names says so, in those words")
    func saysNotVerified() {
        let ops = PlanOutcome.annotations(plan: Self.plan, debrief: Self.debrief(
            changes: [.init(file: "Sources/CanvasCore/PasteHandler.swift", why: "paste handler", hunk: "")],
            didDo: ["paste: added the image branch"],
            verified: ["the classify path still compiles"]
        ))
        #expect(ops[0].text?.contains("not verified") == true)
    }

    @Test("a report with nothing in it annotates nothing")
    func emptyDebriefIsSilent() {
        #expect(PlanOutcome.annotations(plan: Self.plan, debrief: Self.debrief()).isEmpty)
    }

    /// The gate's heading is what says this brief came from a drawing. A run
    /// that never carried one must not have its answer written onto whatever
    /// happens to be on the whiteboard now.
    @Test("only a brief that carried a sealed plan is a plan to report onto")
    func recognisesASealedBrief() {
        #expect(PlanOutcome.cameFromADrawnPlan(brief: "implement it\n\nPlan, as drawn:\n1. a; depends on: none."))
        #expect(!PlanOutcome.cameFromADrawnPlan(brief: "how does the paste path work"))
    }
}

/// VOI-230: a Walk step changes elements already on the whiteboard, by id.
extension DrawPlannerTests {
    static func box(_ id: String, x: Double, y: Double = 0, label: String? = nil) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: y, width: 180, height: 64), label: label ?? id,
                     author: .model)
    }

    static func container(_ id: String, x: Double = 0, y: Double = 300) -> CanvasObject {
        var object = CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: y, width: 240, height: 140),
                                  label: id, author: .model)
        object.style.shape = DrawPlanner.containerShape
        return object
    }

    static func written(_ plan: DrawPlan, _ id: String) -> CanvasObject? {
        for write in plan.writes {
            switch write.op {
            case let .update(object) where object.id == id, let .create(object) where object.id == id: return object
            default: continue
            }
        }
        return nil
    }

    static func applied(_ plan: DrawPlan, to document: CanvasDocument) -> CanvasDocument {
        var next = document
        if case .stale = next.applyBatch(plan.writes) { Issue.record("stale batch") }
        return next
    }

    @Test("move to a point changes x and y, keeps the id and the size")
    func moveToPoint() {
        let d = Self.doc([Self.box("a", x: 0)])
        let plan = DrawPlanner.plan([DrawOperation(op: DrawOperation.move, id: "a", x: 300, y: 200)],
                                    in: d, layout: LayeredLayout())
        #expect(plan.skipped.isEmpty)
        #expect(plan.writes.count == 1)
        guard case let .update(moved) = plan.writes.first?.op else { Issue.record("expected update"); return }
        #expect(moved.id == "a")
        #expect(moved.frame == BoardRect(x: 300, y: 200, width: 180, height: 64))
        #expect(moved.label == "a")
    }

    @Test("move into a container places the element inside the container's bounds")
    func moveIntoContainer() {
        let d = Self.doc([Self.box("b", x: 0), Self.container("queue")])
        let plan = DrawPlanner.plan([DrawOperation(op: DrawOperation.move, id: "b", into: "queue")],
                                    in: d, layout: LayeredLayout())
        #expect(plan.skipped.isEmpty)
        let after = Self.applied(plan, to: d)
        guard let b = after["b"], let queue = after["queue"] else { Issue.record("missing"); return }
        #expect(queue.frame.contains(b.frame), "\(b.frame) inside \(queue.frame)")
        #expect(b.parentID == "queue")
        #expect(b.id == "b")
    }

    @Test("two moves into the same container take different slots, left to right")
    func twoMovesTakeDifferentSlots() {
        let d = Self.doc([Self.box("b", x: 0), Self.box("c", x: 220), Self.container("queue")])
        let plan = DrawPlanner.plan([
            DrawOperation(op: DrawOperation.move, id: "b", into: "queue"),
            DrawOperation(op: DrawOperation.move, id: "c", into: "queue"),
        ], in: d, layout: LayeredLayout())
        #expect(plan.skipped.isEmpty)
        let after = Self.applied(plan, to: d)
        guard let b = after["b"], let c = after["c"], let queue = after["queue"] else { Issue.record("missing"); return }
        #expect(!b.frame.intersects(c.frame))
        #expect(b.frame.minX < c.frame.minX)
        #expect(queue.frame.contains(b.frame)); #expect(queue.frame.contains(c.frame))
    }

    @Test("an element moved out of a container leaves no gap: the rest shift left")
    func movingOutRepacks() {
        let d = Self.doc([Self.box("b", x: 0), Self.box("c", x: 220), Self.container("queue")])
        let filled = Self.applied(DrawPlanner.plan([
            DrawOperation(op: DrawOperation.move, id: "b", into: "queue"),
            DrawOperation(op: DrawOperation.move, id: "c", into: "queue"),
        ], in: d, layout: LayeredLayout()), to: d)
        let firstSlot = filled["b"]!.frame.origin
        let plan = DrawPlanner.plan([DrawOperation(op: DrawOperation.move, id: "b", x: 600, y: 0)],
                                    in: filled, layout: LayeredLayout())
        let after = Self.applied(plan, to: filled)
        #expect(after["c"]?.frame.origin == firstSlot)
        #expect(after["b"]?.parentID == nil)
    }

    @Test("an arrow bound to a moved node still connects to it")
    func arrowFollowsMovedNode() {
        let edge = CanvasObject(id: DrawPlanner.edgeID(from: "a", to: "b"), kind: .edge, frame: .zero,
                                author: .model, edge: .init(from: "a", to: "b"))
        let d = Self.doc([Self.box("a", x: 0), Self.box("b", x: 300), edge])
        let plan = DrawPlanner.plan([DrawOperation(op: DrawOperation.move, id: "b", x: 0, y: 400)],
                                    in: d, layout: LayeredLayout())
        let after = Self.applied(plan, to: d)
        #expect(after["b"]?.frame.origin == BoardPoint(x: 0, y: 400))
        #expect(after[edge.id]?.edge == .init(from: "a", to: "b"))
        let rendered = ElementMapping.render(Array(after.objects.values))
        guard let arrow = rendered.first(where: { $0.id == edge.id }), let points = arrow.points, points.count == 2
        else { Issue.record("no arrow"); return }
        #expect(arrow.endBinding?.elementId == "b")
        let end = BoardPoint(x: arrow.x + points[1][0], y: arrow.y + points[1][1])
        let target = after["b"]!.frame.insetBy(dx: -8, dy: -8)
        #expect(target.contains(end), "arrow ends at \(end), node is at \(after["b"]!.frame)")
    }

    @Test("restyle applies the mapped walk style; the id, label and shape stay")
    func restyleAppliesMappedStyle() {
        var decision = Self.box("a", x: 0)
        decision.style.shape = DrawPlanner.decisionShape
        let d = Self.doc([decision])
        let plan = DrawPlanner.plan([DrawOperation(op: DrawOperation.restyle, id: "a", style: "visited")],
                                    in: d, layout: LayeredLayout())
        #expect(plan.skipped.isEmpty)
        guard let styled = Self.written(plan, "a") else { Issue.record("no write"); return }
        #expect(styled.style.stroke == WalkStyle.visited.stroke)
        #expect(styled.style.fill == WalkStyle.visited.fill)
        #expect(styled.style.shape == DrawPlanner.decisionShape)
        #expect(styled.label == "a")
        #expect(WalkStyle.visited.stroke != nil, "visited is visibly different from normal")
        // Back to normal clears the walk colours.
        let back = DrawPlanner.plan([DrawOperation(op: DrawOperation.restyle, id: "a", style: "normal")],
                                    in: Self.applied(plan, to: d), layout: LayeredLayout())
        #expect(Self.written(back, "a")?.style == CanvasObject.Style(shape: DrawPlanner.decisionShape))
    }

    @Test("an unknown style name is dropped and nothing is written")
    func unknownStyleDropped() {
        let d = Self.doc([Self.box("a", x: 0)])
        let plan = DrawPlanner.plan([DrawOperation(op: DrawOperation.restyle, id: "a", style: "sparkly")],
                                    in: d, layout: LayeredLayout())
        #expect(plan.writes.isEmpty)
        #expect(plan.skipped == ["restyle a: unknown style \"sparkly\""])
    }

    @Test("an unknown id or a move into a non-container is dropped; no element is created")
    func invalidTargetsDropped() {
        let d = Self.doc([Self.box("a", x: 0), Self.box("b", x: 300)])
        let plan = DrawPlanner.plan([
            DrawOperation(op: DrawOperation.move, id: "ghost", x: 10, y: 10),
            DrawOperation(op: DrawOperation.move, id: "a", into: "b"),
            DrawOperation(op: DrawOperation.move, id: "a", into: "nowhere"),
            DrawOperation(op: DrawOperation.move, id: "a"),
            DrawOperation(op: DrawOperation.restyle, id: "ghost", style: "visited"),
        ], in: d, layout: LayeredLayout())
        #expect(plan.writes.isEmpty)
        #expect(plan.created == 0)
        #expect(plan.skipped == [
            "move ghost: unknown \"ghost\"",
            "move a: \"b\" is not a container",
            "move a: unknown container \"nowhere\"",
            "move a: needs into, before, next_to, below, or x and y",
            "restyle ghost: unknown \"ghost\"",
        ])
    }

    @Test("create_node with kind container is drawn as a container box")
    func createContainer() {
        let plan = DrawPlanner.plan([DrawOperation(op: DrawOperation.createNode, id: "queue", label: "Queue",
                                                   kind: "container")], in: CanvasDocument(), layout: LayeredLayout())
        guard case let .create(queue) = plan.writes.first?.op else { Issue.record("expected create"); return }
        #expect(queue.kind == .node)
        #expect(queue.style.shape == DrawPlanner.containerShape)
    }
}

/// VOI-230 fix round: walk containers keep their order, people keep their
/// elements, and the batch edge cases hold.
extension DrawPlannerTests {
    static func person(_ id: String, x: Double, y: Double = 0, parent: String? = nil) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: y, width: 180, height: 64), label: id,
                     author: .user, parentID: parent)
    }

    static func move(_ id: String, into box: String) -> DrawOperation {
        DrawOperation(op: DrawOperation.move, id: id, into: box)
    }

    static func writes(_ plan: DrawPlan, for id: String) -> Int { plan.writes.filter { $0.id == id }.count }

    /// Plans `ops` on `document` and returns the document after them.
    static func step(_ ops: [DrawOperation], on document: CanvasDocument) -> (DrawPlan, CanvasDocument) {
        let plan = DrawPlanner.plan(ops, in: document, layout: LayeredLayout())
        return (plan, applied(plan, to: document))
    }

    @Test("a container created and filled in one batch holds its members in slots")
    func createAndFillInOneBatch() {
        let (plan, after) = Self.step([
            DrawOperation(op: DrawOperation.createNode, id: "queue", label: "Queue", kind: "container"),
            DrawOperation(op: DrawOperation.createNode, id: "b", label: "B"),
            DrawOperation(op: DrawOperation.createNode, id: "c", label: "C"),
            Self.move("c", into: "queue"), Self.move("b", into: "queue"),
        ], on: CanvasDocument())
        #expect(plan.skipped.isEmpty)
        guard let queue = after["queue"], let b = after["b"], let c = after["c"] else { Issue.record("missing"); return }
        #expect(queue.frame.contains(b.frame)); #expect(queue.frame.contains(c.frame))
        #expect(c.frame.maxX < b.frame.minX, "arrival order, not id order")
        #expect(b.parentID == "queue"); #expect(c.parentID == "queue")
    }

    @Test("a create_node whose parent is a walk container takes the next slot")
    func createIntoWalkContainer() {
        let (_, filled) = Self.step([Self.move("c", into: "queue")],
                                    on: Self.doc([Self.box("c", x: 0), Self.container("queue")]))
        let (_, after) = Self.step([DrawOperation(op: DrawOperation.createNode, id: "b", label: "B", parent: "queue")],
                                   on: filled)
        guard let queue = after["queue"], let b = after["b"], let c = after["c"] else { Issue.record("missing"); return }
        #expect(queue.frame.contains(b.frame))
        #expect(c.frame.maxX < b.frame.minX)
        #expect(b.frame.minY == c.frame.minY)
    }

    @Test("a moved container carries its members")
    func movedContainerCarriesMembers() {
        let (_, filled) = Self.step([Self.move("b", into: "queue")],
                                    on: Self.doc([Self.box("b", x: 0), Self.container("queue")]))
        let (_, after) = Self.step([DrawOperation(op: DrawOperation.move, id: "queue", x: 600, y: 600)], on: filled)
        #expect(after["queue"]?.frame.origin == BoardPoint(x: 600, y: 600))
        #expect(after["queue"]!.frame.contains(after["b"]!.frame))
    }

    @Test("two moves of one id in one batch: the last wins, one write")
    func twoMovesOfOneID() {
        let d = Self.doc([Self.box("b", x: 0), Self.container("queue")])
        let (plan, after) = Self.step([Self.move("b", into: "queue"),
                                       DrawOperation(op: DrawOperation.move, id: "b", x: 500, y: 500)], on: d)
        #expect(Self.writes(plan, for: "b") == 1)
        #expect(after["b"]?.frame.origin == BoardPoint(x: 500, y: 500))
        #expect(after["b"]?.parentID == nil)
    }

    @Test("move and restyle of one id in one batch land in one write")
    func moveAndRestyleOfOneID() {
        let d = Self.doc([Self.box("b", x: 0), Self.container("queue")])
        let (plan, after) = Self.step([Self.move("b", into: "queue"),
                                       DrawOperation(op: DrawOperation.restyle, id: "b", style: "queued")], on: d)
        #expect(Self.writes(plan, for: "b") == 1)
        #expect(after["queue"]!.frame.contains(after["b"]!.frame))
        #expect(after["b"]?.style.stroke == WalkStyle.queued.stroke)
    }

    @Test("a later connect does not reflow a container's members: row order and slots stay")
    func connectKeepsRowOrder() {
        let d = Self.doc([Self.box("b", x: 0), Self.box("c", x: 220), Self.container("queue")])
        let (_, filled) = Self.step([Self.move("c", into: "queue"), Self.move("b", into: "queue")], on: d)
        let slots = (filled["c"]!.frame, filled["b"]!.frame, filled["queue"]!.frame)
        let (_, after) = Self.step([
            DrawOperation(op: DrawOperation.createNode, id: "d", label: "D"),
            DrawOperation(op: DrawOperation.connect, from: "b", to: "d"),
            DrawOperation(op: DrawOperation.annotate, id: "c", text: "front of the queue"),
        ], on: filled)
        #expect(after["c"]?.frame == slots.0)
        #expect(after["b"]?.frame == slots.1)
        #expect(after["queue"]?.frame == slots.2)
    }

    @Test("a person's element is not moved by the model; restyle keeps it the person's")
    func personOwnedNotMoved() {
        // The lift mints "user-<element id>" for a box the person drew.
        let mine = ElementMapping.mintedID(for: "rect1")
        let d = Self.doc([Self.person(mine, x: 0), Self.container("queue")])
        let (moved, _) = Self.step([Self.move(mine, into: "queue")], on: d)
        #expect(moved.writes.isEmpty)
        #expect(moved.skipped == ["move \(mine): created by the person"])
        let (_, styled) = Self.step([DrawOperation(op: DrawOperation.restyle, id: mine, style: "visited")], on: d)
        #expect(styled[mine]?.style.stroke == WalkStyle.visited.stroke)
        #expect(styled[mine]?.author == .user)
    }

    @Test("a node Canvas drew stays movable after the person nudged it")
    func nudgedModelNodeStillMoves() {
        // A person's drag stamps the author .user; the id is still Canvas's.
        let d = Self.doc([Self.person("b", x: 40, y: 10), Self.container("queue")])
        let (plan, after) = Self.step([Self.move("b", into: "queue")], on: d)
        #expect(plan.skipped.isEmpty)
        #expect(after["queue"]!.frame.contains(after["b"]!.frame))
        #expect(after["b"]?.author == .user)
    }

    @Test("a member the person created keeps its frame; the others pack around it")
    func personCreatedMemberStays() {
        let mine = ElementMapping.mintedID(for: "rect2")
        let fixed = Self.person(mine, x: 100, y: 300 + LayoutMetrics.labelBand(for: "queue"), parent: "queue")
        let d = Self.doc([Self.box("b", x: 0), Self.container("queue"), fixed])
        let (_, after) = Self.step([Self.move("b", into: "queue")], on: d)
        #expect(after[mine]?.frame == fixed.frame)
        #expect(!after["b"]!.frame.intersects(fixed.frame))
        #expect(after["queue"]!.frame.contains(after["b"]!.frame))
    }

    @Test("two containers created side by side and filled in one batch do not overlap")
    func filledContainersDoNotOverlap() {
        var ops = [
            DrawOperation(op: DrawOperation.createNode, id: "queue", label: "Queue", kind: "container"),
            DrawOperation(op: DrawOperation.createNode, id: "seen", label: "Visited", kind: "container"),
        ]
        for id in ["a", "b", "c", "d"] { ops.append(DrawOperation(op: DrawOperation.createNode, id: id, label: id)) }
        ops += [Self.move("a", into: "queue"), Self.move("b", into: "queue"), Self.move("c", into: "queue"),
                Self.move("d", into: "seen")]
        let (plan, after) = Self.step(ops, on: CanvasDocument())
        #expect(plan.skipped.isEmpty)
        guard let queue = after["queue"], let seen = after["seen"] else { Issue.record("missing"); return }
        #expect(!queue.frame.intersects(seen.frame), "\(queue.frame) vs \(seen.frame)")
        #expect(seen.frame.contains(after["d"]!.frame))
        for id in ["a", "b", "c"] { #expect(queue.frame.contains(after[id]!.frame)) }
    }

    @Test("a container's note moves down with its bottom edge when the box grows")
    func containerNoteFollowsGrowth() {
        var box = Self.container("queue")
        box.frame.size.height = 64
        let note = CanvasObject(id: "n", kind: .note, frame: BoardRect(x: 0, y: 376, width: 200, height: 48),
                                label: "FIFO", author: .model, parentID: "queue")
        let d = Self.doc([Self.box("b", x: 0), box, note])
        let (_, after) = Self.step([Self.move("b", into: "queue")], on: d)
        let grown = after["queue"]!.frame
        #expect(grown.maxY > 364)
        #expect(abs(after["n"]!.frame.minY - grown.maxY - 12) < 0.001)
    }

    @Test("a create into a container deleted later in the batch is named as a create")
    func createIntoDeletedContainerNamed() {
        let d = Self.doc([Self.container("queue")])
        let (plan, _) = Self.step([
            DrawOperation(op: DrawOperation.createNode, id: "b", label: "B", parent: "queue"),
            DrawOperation(op: DrawOperation.delete, id: "queue"),
        ], on: d)
        #expect(plan.skipped == ["create_node b: container \"queue\" was deleted"])
    }

    @Test("an ordinary nested group still grows when a child is drawn inside it (VOI-44)")
    func ordinaryNestingStillGrows() {
        let d = Self.doc([Self.box("auth", x: 80, y: 80)])
        let (plan, after) = Self.step([
            DrawOperation(op: DrawOperation.createNode, id: "auth/signIn", label: "signIn", parent: "auth"),
            DrawOperation(op: DrawOperation.createNode, id: "auth/signOut", label: "signOut", parent: "auth"),
        ], on: d)
        #expect(plan.skipped.isEmpty)
        #expect(after["auth"]!.frame.width > 180)
        #expect(after["auth"]!.frame.contains(after["auth/signIn"]!.frame))
        #expect(after["auth"]!.frame.contains(after["auth/signOut"]!.frame))
    }

    @Test("repacking a container keeps a person's member theirs")
    func repackKeepsAuthor() {
        let d = Self.doc([Self.box("b", x: 0), Self.container("queue"),
                          Self.person("u", x: 600, y: 600, parent: "queue")])
        let (_, after) = Self.step([Self.move("b", into: "queue")], on: d)
        #expect(after["queue"]!.frame.contains(after["u"]!.frame), "the person's member was packed")
        #expect(after["u"]?.author == .user)
    }

    @Test("a note whose parent is the container is not packed as a member")
    func notesAreNotMembers() {
        let note = CanvasObject(id: "n", kind: .note, frame: BoardRect(x: 0, y: 500, width: 200, height: 48),
                                label: "FIFO", author: .model, parentID: "queue")
        let d = Self.doc([Self.box("b", x: 0), Self.container("queue"), note])
        let (_, after) = Self.step([Self.move("b", into: "queue")], on: d)
        #expect(after["n"]?.frame == note.frame)
    }

    @Test("relabelling a container repacks its members under the new label band")
    func relabelRepacks() {
        let (_, filled) = Self.step([Self.move("b", into: "queue")],
                                    on: Self.doc([Self.box("b", x: 0), Self.container("queue")]))
        let long = "Queue of nodes waiting to be visited in breadth first order, front on the left"
        let (_, after) = Self.step([DrawOperation(op: DrawOperation.update, id: "queue", label: long)], on: filled)
        let top = after["queue"]!.frame.minY + LayoutMetrics.labelBand(for: long)
        #expect(after["b"]!.frame.minY >= top)
        #expect(after["queue"]!.frame.contains(after["b"]!.frame))
    }

    @Test("a relabel that grows a shape pushes the shape it would now cover out of the way")
    func relabelGrowthMakesRoom() {
        let d = Self.doc([Self.box("a", x: 0), Self.box("b", x: 0, y: 90)])
        let long = "A much longer label that needs far more lines than a default box has room for"
        let (_, after) = Self.step([DrawOperation(op: DrawOperation.update, id: "a", label: long)], on: d)
        let a = after["a"]!.frame, b = after["b"]!.frame
        #expect(a.height > 64, "the relabel did not grow the box: \(a)")
        #expect(!a.intersects(b), "\(a) covers \(b)")
    }

    @Test("a move that makes a parent cycle with an earlier move in the batch is dropped")
    func cycleWithinBatchDropped() {
        let d = Self.doc([Self.container("p", x: 0, y: 0), Self.container("q", x: 400, y: 0)])
        let (plan, after) = Self.step([Self.move("p", into: "q"), Self.move("q", into: "p")], on: d)
        #expect(plan.skipped == ["move q: \"p\" is inside \"q\""])
        #expect(after["p"]?.parentID == "q")
        #expect(after["q"]?.parentID == nil)
    }

    @Test("a move into a container deleted later in the batch is dropped")
    func moveIntoDeletedContainerDropped() {
        let d = Self.doc([Self.box("b", x: 0), Self.container("queue")])
        let (plan, after) = Self.step([Self.move("b", into: "queue"),
                                       DrawOperation(op: DrawOperation.delete, id: "queue")], on: d)
        #expect(plan.skipped == ["move b: container \"queue\" was deleted"])
        #expect(after["b"]?.frame == d["b"]?.frame)
        #expect(after["b"]?.parentID == nil)
    }

    @Test("notes attached to a moved node move with it")
    func notesFollowMovedNode() {
        let note = CanvasObject(id: "n", kind: .note, frame: BoardRect(x: 0, y: 76, width: 200, height: 48),
                                label: "start", author: .model, parentID: "b")
        let d = Self.doc([Self.box("b", x: 0), note])
        let (_, after) = Self.step([DrawOperation(op: DrawOperation.move, id: "b", x: 300, y: 100)], on: d)
        #expect(after["n"]?.frame.origin == BoardPoint(x: 300, y: 176))
    }
}
