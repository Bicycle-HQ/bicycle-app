import Base
import Foundation
import Whiteboard

/// Draws a pack's `system_map` without a model: layers as stacked containers, modules as children, upward edges painted `bad`. Ids are the plan's node ids, so walk frames can light them.
public enum SketchFieldDrawer {

    static func layerID(_ id: String) -> String { "layer-" + id }

    /// Longer labels made tall boxes that crowded their layer.
    public static let labelLimit = 24

    static func shortLabel(_ label: String) -> String {
        label.count <= labelLimit ? label : String(label.prefix(labelLimit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Each pair once, minus edges a longer path implies. Upward edges are always kept so the coupling stays visible.
    static func reduced(_ edges: [(from: String, to: String, upward: Bool)]) -> [(from: String, to: String, upward: Bool)] {
        var seen = Set<String>()
        let unique = edges.filter { seen.insert($0.from + ">" + $0.to).inserted && $0.from != $0.to }
        var next: [String: Set<String>] = [:]
        for edge in unique { next[edge.from, default: []].insert(edge.to) }
        // The direct edge is skipped at every hop, or a cycle makes an edge look implied by itself.
        func reaches(_ start: String, _ goal: String, skipping direct: (String, String)) -> Bool {
            var stack = [start]
            var visited = Set<String>()
            while let node = stack.popLast() {
                guard visited.insert(node).inserted else { continue }
                for target in next[node] ?? [] where !(node == direct.0 && target == direct.1) {
                    if target == goal { return true }
                    stack.append(target)
                }
            }
            return false
        }
        return unique.filter { $0.upward || !reaches($0.from, $0.to, skipping: ($0.from, $0.to)) }
    }

    /// Every id the map draws, layers first, in order.
    public static func ids(systemMap: [String: Any]) -> [String] {
        let layers = (systemMap["layers"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }.map(layerID)
        let nodes = (systemMap["nodes"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        return layers + nodes
    }

    /// Deletes each id of `previous` the map no longer has first.
    public static func operations(systemMap: [String: Any], replacing previous: Set<String>) -> [DrawOperation] {
        let layers = systemMap["layers"] as? [[String: Any]] ?? []
        let nodes = systemMap["nodes"] as? [[String: Any]] ?? []
        let edges = systemMap["edges"] as? [[String: Any]] ?? []
        let present = Set(ids(systemMap: systemMap))
        var ops = previous.subtracting(present).sorted().map { DrawOperation(op: DrawOperation.delete, id: $0) }
        var previousLayer: String?
        var moves: [DrawOperation] = []
        for layer in layers {
            guard let id = layer["id"] as? String else { continue }
            let box = layerID(id)
            ops.append(DrawOperation(op: DrawOperation.createNode, id: box, label: (layer["name"] as? String) ?? id,
                                     kind: "container"))
            if let above = previousLayer { moves.append(DrawOperation(op: DrawOperation.move, id: box, below: above)) }
            previousLayer = box
        }
        // No path notes on the sketch: they landed on other boxes. Paths stay on the island's Evidence lines.
        for node in nodes {
            guard let id = node["id"] as? String else { continue }
            let layer = (node["layer"] as? String).map(layerID)
            ops.append(DrawOperation(op: DrawOperation.createNode, id: id,
                                     label: shortLabel((node["label"] as? String) ?? id), kind: "node", parent: layer))
        }
        ops += moves
        // Edges carry no labels: they sat across boxes and lines.
        let pairs = edges.compactMap { edge -> (from: String, to: String, upward: Bool)? in
            guard let from = edge["from"] as? String, let to = edge["to"] as? String else { return nil }
            return (from, to, edge["upward"] as? Bool == true)
        }
        for edge in reduced(pairs) {
            ops.append(DrawOperation(op: DrawOperation.connect, from: edge.from, to: edge.to))
            if edge.upward {
                ops.append(DrawOperation(op: DrawOperation.paint, id: DrawPlanner.edgeID(from: edge.from, to: edge.to),
                                         stroke: "bad"))
            }
        }
        return ops
    }

    // MARK: The walk over the drawn map

    /// The sketch ids a step lights and its one line.
    public struct WalkStep: Sendable, Equatable {
        public var ids: [String]
        public var narration: String
    }

    /// The plan's own request-path walk with the model's captions; Bicycle writes no line. Frames naming nothing on the map or with no caption are left out.
    public static func walkSteps(systemMap: [String: Any], planWalk: Any?) -> [WalkStep] {
        guard let walk = planWalk as? [String: Any], let frames = walk["frames"] as? [[String: Any]] else { return [] }
        let known = Set((systemMap["nodes"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
        return frames.compactMap { frame -> WalkStep? in
            let caption = (frame["caption"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lights = (frame["lights"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !caption.isEmpty, !lights.isEmpty else { return nil }
            let ends = lights.components(separatedBy: ">").map { $0.trimmingCharacters(in: .whitespaces) }
            if ends.count == 2, known.contains(ends[0]), known.contains(ends[1]) {
                return WalkStep(ids: [DrawPlanner.edgeID(from: ends[0], to: ends[1]), ends[1]], narration: caption)
            }
            guard known.contains(lights) else { return nil }
            return WalkStep(ids: [lights], narration: caption)
        }
    }
}
