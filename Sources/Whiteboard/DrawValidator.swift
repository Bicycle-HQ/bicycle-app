import Base
import Foundation

// A model-written diagram is checked before drawing; errors go back to the model for one fix-up.

public struct DiagramNode: Equatable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case action, decision, end
        /// Holds nodes moved during a walk (a queue, a visited set). Needs no edge.
        case container
        /// Stands for a node in a container's slot during a walk; the node stays put. Needs no edge.
        case token
        case note
    }

    public var id: String
    public var label: String
    public var kind: Kind
    /// The containing node, or, for a note, the node it is attached to.
    public var parent: String?
    /// `nil` means unverified, which is reported but is not an error.
    public var source: String?

    public init(id: String, label: String, kind: Kind = .action, parent: String? = nil, source: String? = nil) {
        self.id = id
        self.label = label
        self.kind = kind
        self.parent = parent
        self.source = source
    }
}

public struct DiagramEdge: Equatable, Sendable {
    public var from: String
    public var to: String
    public var condition: String?

    public init(from: String, to: String, condition: String? = nil) {
        self.from = from
        self.to = to
        self.condition = condition
    }
}

public struct Diagram: Equatable, Sendable {
    public var nodes: [DiagramNode]
    public var edges: [DiagramEdge]

    public init(nodes: [DiagramNode], edges: [DiagramEdge]) {
        self.nodes = nodes
        self.edges = edges
    }
}

public struct DrawValidation: Equatable, Sendable {
    /// Plain sentences, sent back to the model as they are.
    public var errors: [String]
    public var unverified: [String]

    public var isValid: Bool { errors.isEmpty }

    public init(errors: [String] = [], unverified: [String] = []) {
        self.errors = errors
        self.unverified = unverified
    }
}

public enum DrawValidator {
    public static let maxLabelLength = 60

    public static let noEdgeTail = " has no edge; connect it to the diagram or remove it."

    public static func noEdgeError(_ id: String) -> String { "\"\(id)\"" + noEdgeTail }

    /// `existingIDs` are objects already on the board that the diagram may point at.
    public static func validate(_ diagram: Diagram, existingIDs: Set<String> = []) -> DrawValidation {
        var result = DrawValidation()
        var kinds: [String: DiagramNode.Kind] = [:]
        for node in diagram.nodes {
            if kinds[node.id] != nil { result.errors.append("The id \"\(node.id)\" is used for two nodes.") }
            kinds[node.id] = node.kind
        }
        func isKnown(_ id: String) -> Bool { kinds[id] != nil || existingIDs.contains(id) }

        for node in diagram.nodes {
            if node.label.count > maxLabelLength {
                result.errors.append("The label of \"\(node.id)\" is \(node.label.count) characters; keep it to \(maxLabelLength).")
            }
            if let parent = node.parent, !isKnown(parent) {
                result.errors.append("\"\(node.id)\" names an unknown parent \"\(parent)\".")
            }
            if node.kind != .note, node.kind != .container, node.kind != .token,
               (node.source ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
                result.unverified.append(node.id)
            }
        }

        for edge in diagram.edges {
            for end in [edge.from, edge.to] where !isKnown(end) {
                result.errors.append("The edge \"\(edge.from)\" -> \"\(edge.to)\" names an unknown id \"\(end)\".")
            }
            for end in [edge.from, edge.to] where kinds[end] == .note {
                result.errors.append("The edge \"\(edge.from)\" -> \"\(edge.to)\" uses the note \"\(end)\" as an endpoint; "
                                     + "attach a note to a node with parent instead of an edge.")
            }
        }

        // Nesting counts as structure: a nested node, a parent or a container is not loose.
        let boxes = diagram.nodes.filter { $0.kind != .note }
        let containers = Set(boxes.compactMap(\.parent))
        if boxes.count + existingIDs.subtracting(kinds.keys).count >= 2 {
            let connected = Set(diagram.edges.flatMap { [$0.from, $0.to] })
            for node in boxes where !connected.contains(node.id) && node.parent == nil && !containers.contains(node.id)
                && node.kind != .container && node.kind != .token {
                result.errors.append(noEdgeError(node.id))
            }
        }

        for node in boxes where node.kind == .decision {
            let outgoing = diagram.edges.filter { $0.from == node.id }
            if outgoing.count < 2 {
                result.errors.append("The decision \"\(node.id)\" needs at least 2 outgoing edges; it has \(outgoing.count).")
            }
            var seen: Set<String> = []
            for edge in outgoing {
                let condition = (edge.condition ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                if !seen.insert(condition).inserted {
                    let named = condition.isEmpty ? "no condition" : "\"\(condition)\""
                    result.errors.append("The decision \"\(node.id)\" has two outgoing edges with the same condition (\(named)).")
                }
            }
        }
        return result
    }

    /// The draw tool has no decision kind and no sources, so decision rules never fire and every node is unverified.
    public static func validate(operations: [DrawOperation], existingIDs: Set<String> = []) -> DrawValidation {
        var nodes: [DiagramNode] = []
        var edges: [DiagramEdge] = []
        var references: [(op: String, id: String)] = []
        for op in operations {
            switch op.op {
            case DrawOperation.createNode:
                guard let id = op.id, !id.isEmpty else { continue }
                let node = DiagramNode(id: id, label: op.label ?? "", kind: op.kind == "note" ? .note : .action,
                                       parent: op.parent)
                // A second create_node for the same id relabels it, as in DrawPlanner.
                if let index = nodes.firstIndex(where: { $0.id == id }) {
                    nodes[index].label = op.label ?? nodes[index].label
                } else {
                    nodes.append(node)
                }
            case DrawOperation.connect:
                guard let from = op.from, let to = op.to else { continue }
                edges.append(DiagramEdge(from: from, to: to, condition: op.label))
            case DrawOperation.annotate, DrawOperation.delete, DrawOperation.expand, DrawOperation.collapse:
                if let id = op.id, !id.isEmpty { references.append((op.op, id)) }
            default:
                continue
            }
        }
        var result = validate(Diagram(nodes: nodes, edges: edges), existingIDs: existingIDs)
        let known = Set(nodes.map(\.id)).union(existingIDs)
        for reference in references where !known.contains(reference.id) {
            result.errors.append("\(reference.op) names an unknown id \"\(reference.id)\".")
        }
        return result
    }
}
