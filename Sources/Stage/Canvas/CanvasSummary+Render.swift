import Base
import Foundation

extension CanvasSummary {
    public init(document: CanvasDocument) {
        let objects = document.objects.values.sorted { $0.id < $1.id }
        let islandIDs = Set(objects.filter { $0.kind == .island }.map(\.id))
        let hiddenIDs = Set(objects.filter(\.hidden).map(\.id))
        let nodes = Self.nest(objects.filter { $0.kind == .node || $0.kind == .note })
        let edges: [Edge] = objects.compactMap { object in
            guard object.kind == .edge, let edge = object.edge else { return nil }
            guard !(islandIDs.contains(edge.from) && islandIDs.contains(edge.to)) else { return nil }
            // An edge with a collapsed end is not on the canvas, so the model does not reason over it.
            guard !Self.touchesHidden(object, hiddenIDs: hiddenIDs) else { return nil }
            return Edge(from: edge.from, to: edge.to, label: edge.edgeLabel)
        }
        self.init(nodes: nodes, edges: edges)
    }

    /// Depth-first over `parentID`; siblings keep arrival order. A note is never indented. A
    /// missing parent or a cycle lists the object at the top level.
    static func nest(_ objects: [CanvasObject]) -> [Node] {
        let nodeIDs = Set(objects.filter { $0.kind == .node }.map(\.id))
        var childrenOf: [String: [CanvasObject]] = [:]
        var roots: [CanvasObject] = []
        for object in objects {
            if object.kind == .node, let parent = object.parentID,
               parent != object.id, nodeIDs.contains(parent) {
                childrenOf[parent, default: []].append(object)
            } else {
                roots.append(object)
            }
        }

        // Hidden objects count against their nearest visible ancestor; walking up avoids double counts, `seen` stops cycles.
        let byID = Dictionary(uniqueKeysWithValues: objects.map { ($0.id, $0) })
        var hiddenCounts: [String: Int] = [:]
        for object in objects where object.hidden {
            var seen: Set<String> = [object.id]
            var cursor = object.parentID
            while let id = cursor, let ancestor = byID[id], seen.insert(id).inserted {
                guard ancestor.hidden else { hiddenCounts[id, default: 0] += 1; break }
                cursor = ancestor.parentID
            }
        }

        var out: [Node] = []
        var visited = Set<String>()
        func walk(_ object: CanvasObject, depth: Int) {
            guard visited.insert(object.id).inserted else { return }
            guard !object.hidden else { return }
            out.append(Node(id: object.id, label: object.label,
                            parentID: depth == 0 ? nil : object.parentID, depth: depth,
                            hiddenCount: hiddenCounts[object.id] ?? 0))
            for child in childrenOf[object.id] ?? [] { walk(child, depth: depth + 1) }
        }
        for root in roots { walk(root, depth: 0) }
        // Members of a parent cycle are nobody's root; list them rather than lose them.
        for object in objects { walk(object, depth: 0) }
        return out
    }

    /// Empty when there is nothing to say. Two-space indent per level; the cap counts nested nodes too.
    public func render(cap: Int = 40) -> String {
        guard !isEmpty else { return "" }
        func more(_ total: Int) -> String { total > cap ? " · and \(total - cap) more" : "" }
        var lines: [String] = []
        if !nodes.isEmpty {
            lines.append("nodes:")
            for node in nodes.prefix(cap) {
                let text = node.label.map { "\(node.id) \"\($0)\"" } ?? node.id
                lines.append(String(repeating: "  ", count: node.depth) + text)
                // A collapsed subtree is one line, not counted against `cap`.
                if node.hiddenCount > 0 {
                    let noun = node.hiddenCount == 1 ? "part" : "parts"
                    lines.append(String(repeating: "  ", count: node.depth + 1)
                        + "(\(node.hiddenCount) \(noun) hidden inside \(node.label ?? node.id))")
                }
            }
            if nodes.count > cap { lines.append("· and \(nodes.count - cap) more") }
        }
        if !edges.isEmpty {
            let edgeText = edges.prefix(cap).map { e in
                e.label.map { "\(e.from) -> \(e.to) \"\($0)\"" } ?? "\(e.from) -> \(e.to)"
            }.joined(separator: " · ")
            lines.append("edges: \(edgeText)\(more(edges.count))")
        }
        return lines.joined(separator: "\n")
    }
}
