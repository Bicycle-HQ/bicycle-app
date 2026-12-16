import Foundation

/// What is drawn on a board, sent beside a dispatch's task as reference context, never as a request to change it.
public struct DrawnPlan: Sendable, Equatable {
    public struct Node: Sendable, Equatable {
        public let id: String
        public let label: String
        /// In id order, so the same whiteboard always renders the same brief.
        public let details: [String]
        /// Labels of nodes with an edge into this one: `connect(from, to)` means "to waits for from".
        public let dependsOn: [String]

        public init(id: String, label: String, details: [String] = [], dependsOn: [String] = []) {
            self.id = id; self.label = label; self.details = details; self.dependsOn = dependsOn
        }
    }

    public let nodes: [Node]

    public init(nodes: [Node]) { self.nodes = nodes }

    public var isEmpty: Bool { nodes.isEmpty }

    /// Kept only so `PlanOutcome` recognises old runs.
    public static let heading = "Plan, as drawn:"

    /// `"1. accept images — the paste handler; depends on: none."` in layout order. No annotation drops the dash;
    /// no dependencies says "none".
    public func rendered() -> String {
        nodes.enumerated().map { index, node in
            var line = "\(index + 1). \(node.label)"
            if !node.details.isEmpty { line += " — " + node.details.joined(separator: "; ") }
            line += "; depends on: " + (node.dependsOn.isEmpty ? "none" : node.dependsOn.joined(separator: ", "))
            return line + "."
        }.joined(separator: "\n")
    }

    /// The whole plan when `ids` is empty.
    public func narrowed(to ids: Set<String>) -> DrawnPlan {
        guard !ids.isEmpty else { return self }
        let kept = nodes.filter { ids.contains($0.id) }
        return DrawnPlan(nodes: kept)
    }

    /// Nodes only: a note with a parent folds into its node. Ordered top to bottom, left to right, then id.
    @MainActor
    public init(document: CanvasDocument) {
        let objects = document.objects.values.filter { !$0.hidden }
        let hidden = Set(document.objects.values.filter(\.hidden).map(\.id))

        var details: [String: [String]] = [:]
        for object in objects where object.kind == .note {
            guard let parent = object.parentID, let text = object.label else { continue }
            details[parent, default: []].append(text)
        }
        var incoming: [String: [String]] = [:]
        for object in objects where object.kind == .edge {
            guard let edge = object.edge,
                  !hidden.contains(edge.from), !hidden.contains(edge.to)
            else { continue }
            incoming[edge.to, default: []].append(edge.from)
        }

        let steps = objects
            .filter { $0.kind == .node || ($0.kind == .note && $0.parentID == nil) }
            .sorted { lhs, rhs in
                if lhs.frame.minY != rhs.frame.minY { return lhs.frame.minY < rhs.frame.minY }
                if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
                return lhs.id < rhs.id
            }
        let labels = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, $0.label ?? $0.id) })

        self.nodes = steps.map { object in
            Node(
                id: object.id,
                label: object.label ?? object.id,
                details: (details[object.id] ?? []).sorted(),
                // By the label the person sees, not the model's slug.
                dependsOn: (incoming[object.id] ?? []).sorted().compactMap { labels[$0] }
            )
        }
    }
}
