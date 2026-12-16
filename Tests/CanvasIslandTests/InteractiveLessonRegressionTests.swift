import Foundation
import Testing
@testable import Base
@testable import Whiteboard
@testable import Compose
@testable import Stage

@Suite("Interactive lesson regressions")
struct InteractiveLessonRegressionTests {
    @Test("New table cells exist before focus and blank cells survive rendering")
    func cellsRemainAddressable() {
        let table = CanvasTable(columns: ["Method", "Rounds"], rows: [["Draft", ""]],
                                columnCharacters: [10, 8], rowLines: [1, 1])
        var create = DrawOperation(op: DrawOperation.table, id: "cost", label: "Work")
        create.table = table
        let focus = DrawOperation(op: DrawOperation.restyle, id: "cost_2_c2", style: "current")
        let present = WalkScript.present([create, focus], in: CanvasDocument())
        #expect(!present.drifted)
        #expect(present.kept.count == 2)
        let plan = DrawPlanner.plan(present.kept, in: CanvasDocument(), layout: LayeredLayout())
        #expect(plan.skipped.isEmpty)
        var document = CanvasDocument()
        _ = document.applyBatch(plan.writes)
        let elements = ElementMapping.render(Array(document.objects.values))
        let cell = elements.first { $0.id == "cost_2_c2" }
        #expect(cell != nil)
        #expect(cell?.type == "rectangle")
        #expect(elements.filter { $0.type == "text" }.allSatisfy { $0.text?.isEmpty == false })
    }

    @Test("Adding compiled settling edits preserves the experiment namespace")
    func namespaceSurvivesSettling() {
        let board = CollaborationBoard(nodes: [DiagramNode(id: "a", label: "A")])
        var script = WalkScript.build([.init(narration: "A changes.", ops: [.update(id: "a", label: "B")])],
                                      drawingID: "island-main", after: board)
        script.exampleNamespace = "d1234_"
        let edited = script.adding([DrawOperation(op: DrawOperation.annotate, id: "a", text: "Settled")],
                                   toStep: "s1")
        #expect(edited.exampleNamespace == "d1234_")
    }

    @Test("An observation title restores the example overview")
    @MainActor
    func observationKeepsContext() {
        let title = CanvasObject(id: "walk_title", kind: .note, frame: .zero, label: "Compare", author: .model)
        let point = CanvasObject(id: "point", kind: .node, frame: .zero, label: "Point", author: .model)
        let document = CanvasDocument(objects: [title.id: title, point.id: point])
        #expect(BoardCanvasCoordinator.walkStepNeedsOverview([title.id], in: document))
        #expect(!BoardCanvasCoordinator.walkStepNeedsOverview([title.id, point.id], in: document))
    }

    @Test("A newly created replacement follows existing items in the same frame")
    func mixedNewAndExistingItemsKeepOrder() throws {
        let object: [String: Any] = [
            "things": [["id": "a", "label": "A"], ["id": "b", "label": "B"], ["id": "c", "label": "C"]],
            "holders": [["id": "draft", "label": "Draft", "holds": ["a", "b"]],
                        ["id": "output", "label": "Output", "holds": []]],
            "steps": [["title": "Accept and replace", "do": [
                ["op": "put", "thing": "a", "into": "output", "at": "back"],
                ["op": "put", "thing": "b", "into": "output", "at": "back"],
                ["op": "put", "thing": "c", "into": "output", "at": "back"]]]]
        ]
        let form = try #require(ExampleForm.parse(object))
        let compilation = try #require(ExampleExperimentCompilation(form: form, namespace: "d1234_"))
        var document = CanvasDocument()
        _ = document.applyBatch(DrawPlanner.plan(compilation.operations, in: document, layout: LayeredLayout()).writes)
        let script = compilation.script(drawingID: "island-main", document: document)
        let step = try #require(script.steps.first)
        let plan = WalkScript.plan(step, in: document, layout: LayeredLayout())
        #expect(plan.skipped.isEmpty)
        _ = document.applyBatch(plan.writes)
        #expect(WhiteboardWalk(objects: Array(document.objects.values)).holds["d1234_output"] == ["d1234_a", "d1234_b", "d1234_c"])
    }

    @Test("Updating a fresh item does not overwrite its final holder placement")
    func freshItemUpdateKeepsPlacement() throws {
        let object: [String: Any] = [
            "things": [["id": "a", "label": "A", "values": ["finish": 0]]],
            "holders": [["id": "queue", "label": "Queue", "holds": []]],
            "steps": [["title": "Run A", "do": [
                ["op": "put", "thing": "a", "into": "queue", "at": "back"],
                ["op": "set", "thing": "a", "name": "finish", "value": 4]]]]
        ]
        let form = try #require(ExampleForm.parse(object))
        let compilation = try #require(ExampleExperimentCompilation(form: form, namespace: "d1234_"))
        var document = CanvasDocument()
        _ = document.applyBatch(DrawPlanner.plan(compilation.operations, in: document, layout: LayeredLayout()).writes)
        let script = compilation.script(drawingID: "island-main", document: document)
        let step = try #require(script.steps.first)
        let plan = WalkScript.plan(step, in: document, layout: LayeredLayout())
        #expect(plan.skipped.isEmpty)
        #expect(plan.writes.filter { $0.id == "d1234_a" }.count == 1)
        _ = document.applyBatch(plan.writes)
        #expect(document["d1234_a"]?.parentID == "d1234_queue")
        #expect(document["d1234_a"]?.label?.contains("finish=4") == true)
    }

    @Test("Active table text has one stamped layer and its role survives the bridge")
    func activeCellRemainsText() {
        var cell = CanvasObject(id: "cell", kind: .node,
                                frame: .init(x: 0, y: 0, width: 80, height: 25), label: "6", author: .model)
        cell.style.shape = DrawPlanner.tableCellShape
        cell.style.fill = "note"
        let rendered = ElementMapping.render([cell]).filter { $0.customData.id == "cell" }
        #expect(rendered.count == 1)
        #expect(rendered.first?.type == "text")
        #expect(rendered.first?.text == "6")
        let inbound = IslandElement(id: "cell", type: "text", x: 0, y: 0, width: 80, height: 25,
                                    customData: ["id": "cell", "kind": "node", "author": "model", "role": "table-cell"])
        #expect(inbound.mappable.customData?.role == "table-cell")
    }

    @Test("Local inputs survive parsing, replay lowering and record round trips")
    func controlsSurviveRecord() throws {
        let object: [String: Any] = [
            "things": [["id": "a", "label": "A", "values": ["n": 1]]],
            "steps": [["title": "Change", "do": [["op": "set", "thing": "a", "name": "n", "value": 2]]]],
            "experiment": ["inputs": [["id": "n", "label": "Amount", "kind": "number", "min": 1,
                                        "max": 5, "step": 1, "value": 1]],
                           "compute": "base.things[0].values.n=i.n; return base;"]
        ]
        let form = try #require(ExampleForm.parse(object))
        let record = try #require(form.played().form.lowered().record)
        let roundTrip = try #require(ExampleRecord.parse(record.prefixed("d1234_").jsonObject))
        #expect(roundTrip.primitives?.experiment?.inputs.first?.id == "n")
        #expect(roundTrip.primitives?.experiment?.compute == form.experiment?.compute)
    }
    @Test("display projections preserve complete state and survive saved record replay")
    func displayIsOnlyAProjection() throws {
        let object: [String: Any] = [
            "say": "We need to find a matching item without inspecting every item.",
            "things": [["id": "a", "label": "A", "values": ["value": 0, "internal": 42], "display": ["value"]]],
            "holders": [["id": "row", "label": "Row", "holds": ["a"]]],
            "steps": [["title": "Update A", "do": [["op": "set", "thing": "a", "name": "value", "value": 1]]]]
        ]
        let form = try #require(ExampleForm.parse(object))
        let compilation = try #require(ExampleExperimentCompilation(form: form, namespace: "test_"))
        let created = try #require(compilation.operations.first { $0.id == "test_a" && $0.op == DrawOperation.createNode })
        #expect(created.label == "A · 0")
        #expect(form.readout("a", in: form.snapshots[0])?.contains("internal=42") == true)
        let saved = try #require(ExampleRecord.parse(compilation.record.jsonObject))
        let replay = try #require(saved.primitives)
        let fields = try #require((replay.jsonObject["things"] as? [[String: Any]])?.first)
        #expect(fields["display"] as? [String] == ["value"])
        #expect(replay.snapshots.last?.values[replay.things[0].id]?["internal"] == "42")
        let legacy = ExampleForm(things: [.init(id: "b", label: "B", values: ["distance": "7"])])
        #expect(legacy.readout("b", in: legacy.snapshots[0]) == "distance=7")
        var labels = form
        labels.things[0].display = []
        #expect(labels.displayReadout("a", in: labels.snapshots[0]) == nil)
        labels.things[0].display = ["unknown"]
        #expect(labels.displayReadout("a", in: labels.snapshots[0]) == labels.readout("a", in: labels.snapshots[0]))
    }

    @Test("compact item text wraps to its own width rather than a generic node width")
    func compactLabelsFitTheirTextBounds() throws {
        var item = CanvasObject(id: "item", kind: .node,
            frame: .init(x: 0, y: 0, width: 140, height: 140), label: "Cell 1 · state=on", author: .model)
        item.style.shape = DrawPlanner.itemShape
        let text = try #require(ElementMapping.render([item]).first { $0.type == "text" })
        for line in (text.text ?? "").components(separatedBy: "\n") {
            #expect(ElementMapping.labelWidth(line) <= text.width + 0.01)
        }
        #expect(text.originalText == item.label)
    }

    @Test("long item readouts fit the ellipse and growing a member preserves row order")
    func growingReadoutReflowsItsRow() throws {
        var makeRow = DrawOperation(op: DrawOperation.createNode, id: "row", label: "Row", kind: "container")
        makeRow.parent = nil
        var makeA = DrawOperation(op: DrawOperation.createNode, id: "a", label: "A", kind: "item")
        makeA.parent = "row"
        var makeB = DrawOperation(op: DrawOperation.createNode, id: "b", label: "B", kind: "item")
        makeB.parent = "row"
        var document = CanvasDocument()
        _ = document.applyBatch(DrawPlanner.plan([makeRow, makeA, makeB], in: document, layout: LayeredLayout()).writes)
        let label = "A · positions=1, 5, result=possibly present"
        _ = document.applyBatch(DrawPlanner.plan([DrawOperation(op: DrawOperation.update, id: "a", label: label)],
            in: document, layout: LayeredLayout()).writes)
        let a = try #require(document["a"]), b = try #require(document["b"])
        #expect(!a.frame.intersects(b.frame))
        #expect(WhiteboardWalk(objects: Array(document.objects.values)).holds["row"] == ["a", "b"])
        let text = try #require(ElementMapping.render([a]).first { $0.type == "text" })
        let radius = a.frame.width / 2
        let cornerDistanceSquared = pow(text.width / 2, 2) + pow(text.height / 2, 2)
        #expect(cornerDistanceSquared <= Double(radius * radius))
        #expect(text.height <= a.frame.height)
    }

}
