import Foundation
import Testing
@testable import Base
@testable import Compose

/// Architecture pack: `system_map` becomes a layered drawing on the sketch.
@Suite
struct SketchFieldDrawerTests {

    static var map: [String: Any] { [
        "layers": [["id": "ui", "name": "UI", "purpose": "what the person sees"],
                   ["id": "core", "name": "Core", "purpose": "rules"]],
        "nodes": [["id": "app", "label": "App", "layer": "ui", "path": "Sources/App", "kind": "entry"],
                  ["id": "rules", "label": "Rules", "layer": "core", "kind": "module"]],
        "edges": [["from": "app", "to": "rules", "label": "asks", "kind": "calls"],
                  ["from": "rules", "to": "app", "kind": "event", "upward": true]],
    ] }

    @Test("system_map becomes layer containers, child nodes and edges, in that order")
    func systemMapBecomesGroupedDrawOps() {
        let ops = SketchFieldDrawer.operations(systemMap: Self.map, replacing: [])
        let creates = ops.filter { $0.op == DrawOperation.createNode }
        #expect(creates.map(\.id) == ["layer-ui", "layer-core", "app", "rules"])
        #expect(creates[0].kind == "container" && creates[0].label == "UI")
        #expect(creates[2].parent == "layer-ui" && creates[3].parent == "layer-core")
        // Layers are stacked top to bottom.
        #expect(ops.contains { $0.op == DrawOperation.move && $0.id == "layer-core" && $0.below == "layer-ui" })
        let connects = ops.filter { $0.op == DrawOperation.connect }
        #expect(connects.map { "\($0.from!)>\($0.to!)" } == ["app>rules", "rules>app"])
        // Board 2026-11-10: path notes landed on top of other boxes. Paths
        // live on the island's Evidence lines, not on the sketch.
        #expect(!ops.contains { $0.op == DrawOperation.annotate })
        #expect(SketchFieldDrawer.ids(systemMap: Self.map) == ["layer-ui", "layer-core", "app", "rules"])
    }

    @Test("an upward edge is painted red")
    func upwardEdgeDashedRed() {
        let ops = SketchFieldDrawer.operations(systemMap: Self.map, replacing: [])
        let paints = ops.filter { $0.op == DrawOperation.paint }
        #expect(paints.map(\.id) == ["edge:rules->app"])
        #expect(paints.first?.stroke == "bad")
    }

    @Test("a redraw deletes the nodes no longer in the map, and nothing else")
    func redrawDeletesRemovedNodes() {
        let ops = SketchFieldDrawer.operations(systemMap: Self.map, replacing: ["app", "old", "layer-gone"])
        #expect(ops.filter { $0.op == DrawOperation.delete }.map(\.id) == ["layer-gone", "old"])
        #expect(ops.first?.op == DrawOperation.delete)
    }

    @Test("edges carry no label on the sketch: labels sat across boxes and lines")
    func edgesHaveNoLabels() {
        let ops = SketchFieldDrawer.operations(systemMap: Self.map, replacing: [])
        #expect(ops.filter { $0.op == DrawOperation.connect }.allSatisfy { $0.label == nil })
    }

    @Test("a long node label is cut to a short box label")
    func longLabelsAreCut() {
        var map = Self.map
        map["nodes"] = [["id": "kits", "label": "Echo, SmartTurn, Embedding, Settings, Browser", "layer": "ui"]]
        map["edges"] = []
        let label = SketchFieldDrawer.operations(systemMap: map, replacing: [])
            .first { $0.op == DrawOperation.createNode && $0.id == "kits" }?.label ?? ""
        #expect(label.count <= SketchFieldDrawer.labelLimit + 1)
        #expect(label.hasSuffix("…"))
    }

    @Test("an edge implied by a longer path is not drawn (transitive reduction)")
    func impliedEdgesAreDropped() {
        var map = Self.map
        map["nodes"] = [["id": "a", "label": "A", "layer": "ui"], ["id": "b", "label": "B", "layer": "core"],
                        ["id": "c", "label": "C", "layer": "core"]]
        map["edges"] = [["from": "a", "to": "b"], ["from": "b", "to": "c"], ["from": "a", "to": "c"],
                        ["from": "a", "to": "b"]]
        let drawn = SketchFieldDrawer.operations(systemMap: map, replacing: [])
            .filter { $0.op == DrawOperation.connect }.map { "\($0.from!)>\($0.to!)" }
        #expect(drawn == ["a>b", "b>c"])
    }

    @Test("an upward edge is kept even when implied, so the coupling stays visible")
    func upwardEdgesAreKept() {
        var map = Self.map
        map["nodes"] = [["id": "a", "label": "A", "layer": "ui"], ["id": "b", "label": "B", "layer": "core"],
                        ["id": "c", "label": "C", "layer": "core"]]
        map["edges"] = [["from": "c", "to": "b"], ["from": "b", "to": "a"], ["from": "c", "to": "a", "upward": true]]
        let drawn = SketchFieldDrawer.operations(systemMap: map, replacing: [])
            .filter { $0.op == DrawOperation.connect }.map { "\($0.from!)>\($0.to!)" }
        #expect(drawn.contains("c>a"))
    }
}
