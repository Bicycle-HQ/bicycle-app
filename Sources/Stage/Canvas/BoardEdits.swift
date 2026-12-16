import Foundation
import Base

// The person's whiteboard edits, classified against the document's copy before the merge. `EditResponseGate` decides whether to answer.

public enum BoardEditClassifier {

    public struct Colours: Sendable, Equatable {
        public var stroke: String?
        public var background: String?

        public init(stroke: String?, background: String?) {
            self.stroke = stroke
            self.background = background
        }

        /// Case-insensitive ("#E03131" is "#e03131").
        func sameAs(_ other: Colours) -> Bool {
            stroke?.lowercased() == other.stroke?.lowercased()
                && background?.lowercased() == other.background?.lowercased()
        }
    }

    /// Fraction of the element's larger side.
    public static let smallMoveFraction: Double = 0.5
    /// Points; smaller frame changes are rounding.
    static let tolerance: Double = 1

    /// `before` is nil for a new object. A cleared parent leaves a group; a centre inside a new
    /// group joins it; a size change with a steady centre is a resize.
    public static func kinds(before: CanvasObject?, after: CanvasObject, groups: [CanvasObject] = [],
                             previousColours: Colours? = nil, pageColours: Colours? = nil) -> [Decide.ChangeKind] {
        guard let before else { return [.added(element(after))] }
        var kinds: [Decide.ChangeKind] = []
        if after.kind == .edge {
            if before.edge?.from != after.edge?.from || before.edge?.to != after.edge?.to {
                kinds.append(.rewired)
            } else if !sameLabel(before.edge?.edgeLabel, after.edge?.edgeLabel) {
                kinds.append(.renamed)
            }
        } else {
            if !sameLabel(before.label, after.label) { kinds.append(.renamed) }
            if let frameKind = frameKind(before: before, after: after, groups: groups) { kinds.append(frameKind) }
        }
        if let previousColours, let pageColours, !previousColours.sameAs(pageColours) {
            kinds.append(.restyled)
        }
        return kinds
    }

    public static func deletedKind(_ object: CanvasObject) -> Decide.ChangeKind {
        .deleted(element(object))
    }

    public static func group(containing object: CanvasObject, in groups: [CanvasObject]) -> CanvasObject? {
        let centre = BoardPoint(x: object.frame.midX, y: object.frame.midY)
        return groups.first { $0.id != object.id && $0.frame.contains(centre) }
    }

    /// Equal once whitespace is removed: the page word-wraps narrow nodes inside words ("Star t"), which is not a rename.
    static func sameLabel(_ a: String?, _ b: String?) -> Bool {
        func squeezed(_ text: String?) -> String? {
            guard let text = text?.filter({ !$0.isWhitespace }), !text.isEmpty else { return nil }
            return text
        }
        return squeezed(a) == squeezed(b)
    }

    private static func element(_ object: CanvasObject) -> Decide.ChangeKind.Element {
        object.kind == .edge ? .edge : .node
    }

    private static func frameKind(before: CanvasObject, after: CanvasObject,
                                  groups: [CanvasObject]) -> Decide.ChangeKind? {
        let a = before.frame, b = after.frame
        let dx = b.midX - a.midX, dy = b.midY - a.midY
        let shift = (dx * dx + dy * dy).squareRoot()
        let dw = abs(b.width - a.width), dh = abs(b.height - a.height)
        let sizeChanged = dw > tolerance || dh > tolerance
        guard shift > tolerance || sizeChanged else { return nil }
        if before.parentID != nil, after.parentID == nil { return .movedOutOfGroup }
        if after.parentID == nil, let group = group(containing: after, in: groups), group.id != before.parentID {
            return .movedIntoGroup
        }
        // A corner drag moves the centre by half the size change.
        if sizeChanged, shift <= max(dw, dh) / 2 + tolerance { return .resized }
        return .moved(small: shift < max(a.width, a.height) * smallMoveFraction)
    }

    // MARK: - Words

    public static func name(_ object: CanvasObject, labels: [String: String]) -> String {
        if object.kind == .edge {
            return "the arrow " + ends(object, labels: labels)
        }
        guard let label = collapsed(object.label) else { return object.kind == .note ? "a note" : "a box" }
        let kind = object.kind == .note ? "note" : object.kind == .group ? "group" : "node"
        return kind + " \"" + label + "\""
    }

    private static func ends(_ edge: CanvasObject, labels: [String: String]) -> String {
        func end(_ id: String?) -> String { collapsed(id.flatMap { labels[$0] }) ?? "a box" }
        return "from \(end(edge.edge?.from)) to \(end(edge.edge?.to))"
    }

    private static func collapsed(_ text: String?) -> String? {
        guard let text = text?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !text.isEmpty
        else { return nil }
        return text
    }

    public static func words(_ kind: Decide.ChangeKind, before: CanvasObject?, after: CanvasObject,
                             labels: [String: String], groups: [CanvasObject] = []) -> String {
        let name = name(after, labels: labels)
        switch kind {
        case .added(.edge):
            return "added an arrow " + ends(after, labels: labels)
        case .added(.node):
            return collapsed(after.label) == nil ? "added a box" : "added " + name
        case .deleted:
            return "deleted " + name
        case .movedIntoGroup:
            let group = collapsed(group(containing: after, in: groups)?.label)
            return "moved \(name) into " + (group.map { "the group \"\($0)\"" } ?? "a group")
        case .movedOutOfGroup:
            let group = collapsed(before?.parentID.flatMap { id in groups.first { $0.id == id } }?.label)
            return "moved \(name) out of " + (group.map { "the group \"\($0)\"" } ?? "its group")
        case .renamed where after.kind == .edge:
            return "relabelled \(name) as \"\(collapsed(after.edge?.edgeLabel) ?? "")\""
        case .renamed:
            let old = before.map { Self.name($0, labels: labels) } ?? name
            return "renamed \(old) to \"\(collapsed(after.label) ?? "")\""
        case .rewired:
            let old = before.map { ends($0, labels: labels) + " " } ?? ""
            return "changed the arrow \(old)so it now goes " + ends(after, labels: labels)
        case .moved:
            return "moved " + name
        case .resized:
            return "resized " + name
        case .restyled:
            return "changed the colour of " + name
        }
    }
}
