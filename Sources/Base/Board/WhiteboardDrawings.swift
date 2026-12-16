import Foundation

/// Boxes joined by arrows or a shared container. Jev can name a drawing, a walk follows arrow order, the view fits it.
public struct BoardDrawing: Sendable, Equatable {
    /// Boxes, containers, arrows, and notes inside a container.
    public var ids: Set<String>
    /// Topological; ties and cycles broken by reading order.
    public var boxes: [String]
    /// In `boxes` order; unlabelled boxes left out.
    public var labels: [String]
    public var title: String
    /// Whiteboard coordinates.
    public var bounds: BoardRect

    public var anchor: String? { boxes.first }
}

public enum WhiteboardDrawings {

    /// In reading order. Islands, hidden objects and arrows to islands are left out; text or notes alone are no drawing.
    public static func all(_ objects: [CanvasObject]) -> [BoardDrawing] {
        let shown = objects.filter { $0.kind != .island && !$0.hidden }
        let byID = Dictionary(shown.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var group = Dictionary(uniqueKeysWithValues: shown.filter { $0.kind != .edge }.map { ($0.id, $0.id) })
        func find(_ id: String) -> String {
            var id = id
            while let up = group[id], up != id { id = up }
            return id
        }
        func join(_ a: String, _ b: String) {
            guard group[a] != nil, group[b] != nil else { return }
            let (ra, rb) = (find(a), find(b))
            if ra != rb { group[rb] = ra }
        }
        let edges = shown.filter { $0.kind == .edge }
        for edge in edges { if let payload = edge.edge { join(payload.from, payload.to) } }
        for object in shown where object.kind != .edge { if let parent = object.parentID { join(parent, object.id) } }
        var members: [String: [CanvasObject]] = [:]
        for object in shown where object.kind != .edge { members[find(object.id), default: []].append(object) }
        var drawings: [BoardDrawing] = []
        for (_, inside) in members {
            let boxes = inside.filter { $0.kind == .node || $0.kind == .group }
            guard !boxes.isEmpty else { continue }
            let ids = Set(inside.map(\.id))
            let arrows = edges.filter { edge in
                guard let payload = edge.edge else { return false }
                return ids.contains(payload.from) && ids.contains(payload.to)
            }
            let order = arrowOrder(boxes, arrows: arrows)
            let labels = order.compactMap { byID[$0]?.label?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let container = inside.first { object in
                object.kind == .group && inside.contains { $0.parentID == object.id }
                    && !(object.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let title = container?.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? labels.first ?? "a drawing"
            let frames = (inside + arrows).map(\.frame).filter { !$0.isNull && !$0.isInfinite }
            let bounds = frames.dropFirst().reduce(frames.first ?? .zero) { $0.union($1) }
            drawings.append(BoardDrawing(ids: ids.union(arrows.map(\.id)), boxes: order, labels: labels,
                                              title: title, bounds: bounds))
        }
        return drawings.sorted { a, b in
            let (fa, fb) = (a.boxes.first.flatMap { byID[$0] }, b.boxes.first.flatMap { byID[$0] })
            guard let fa, let fb else { return a.title < b.title }
            return readingOrder(fa, fb)
        }
    }

    public static func drawing(containing id: String, in objects: [CanvasObject]) -> BoardDrawing? {
        all(objects).first { $0.ids.contains(id) }
    }

    /// 40-point rows, then left to right (the cue table's order).
    static func readingOrder(_ a: CanvasObject, _ b: CanvasObject) -> Bool {
        let rowA = Int((a.frame.minY / 40).rounded(.down)), rowB = Int((b.frame.minY / 40).rounded(.down))
        if rowA != rowB { return rowA < rowB }
        if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
        return a.id < b.id
    }

    /// A cycle is entered at its first box in reading order.
    static func arrowOrder(_ boxes: [CanvasObject], arrows: [CanvasObject]) -> [String] {
        let ids = Set(boxes.map(\.id))
        var incoming: [String: Int] = Dictionary(uniqueKeysWithValues: boxes.map { ($0.id, 0) })
        var next: [String: [String]] = [:]
        for arrow in arrows {
            guard let payload = arrow.edge, ids.contains(payload.from), ids.contains(payload.to),
                  payload.from != payload.to else { continue }
            next[payload.from, default: []].append(payload.to)
            incoming[payload.to, default: 0] += 1
        }
        var remaining = boxes.sorted(by: readingOrder)
        var order: [String] = []
        while !remaining.isEmpty {
            let index = remaining.firstIndex { (incoming[$0.id] ?? 0) == 0 } ?? 0
            let box = remaining.remove(at: index)
            order.append(box.id)
            for target in next[box.id] ?? [] { incoming[target, default: 0] -= 1 }
        }
        return order
    }
}
