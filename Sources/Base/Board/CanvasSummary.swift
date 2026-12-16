import Foundation

/// What the model is told is on the canvas: ids and labels, never geometry. In the prompt's volatile half.
public struct CanvasSummary: Equatable, Sendable {
    public struct Node: Equatable, Sendable {
        public let id: String
        public let label: String?
        public let parentID: String?
        /// For indentation; derived at build time. A node whose parent is not on the canvas is 0.
        public let depth: Int
        /// Objects hidden inside at every depth (a collapsed subtree); rendered as one line.
        public let hiddenCount: Int

        public init(id: String, label: String?, parentID: String? = nil, depth: Int = 0,
                    hiddenCount: Int = 0) {
            self.id = id
            self.label = label
            self.parentID = parentID
            self.depth = depth
            self.hiddenCount = hiddenCount
        }
    }
    public struct Edge: Equatable, Sendable {
        public let from: String
        public let to: String
        public let label: String?
        public init(from: String, to: String, label: String?) { self.from = from; self.to = to; self.label = label }
    }

    public let nodes: [Node]
    public let edges: [Edge]

    /// Public so Stage's `init(document:)` can build one across the module boundary.
    public init(nodes: [Node], edges: [Edge]) {
        self.nodes = nodes
        self.edges = edges
    }

    /// Shared with `pushScene` so the picture and the model's summary agree on which edges exist.
    public static func touchesHidden(_ object: CanvasObject, hiddenIDs: Set<String>) -> Bool {
        guard !hiddenIDs.isEmpty, object.kind == .edge, let edge = object.edge else { return false }
        return hiddenIDs.contains(edge.from) || hiddenIDs.contains(edge.to)
    }

    public var isEmpty: Bool { nodes.isEmpty && edges.isEmpty }

    /// An island-to-island edge: a conversation link, never a diagram edge. Routed to `conversationEdges`.
    public static func isConversationEdge(_ object: CanvasObject, in document: CanvasDocument) -> Bool {
        guard object.kind == .edge, let edge = object.edge else { return false }
        let islandIDs = Set(document.objects.values.filter { $0.kind == .island }.map(\.id))
        return islandIDs.contains(edge.from) && islandIDs.contains(edge.to)
    }
}
