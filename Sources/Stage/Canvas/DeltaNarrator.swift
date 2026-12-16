import Foundation
import Base

/// Every string is golden; the voice model reads it verbatim. Model-authored diffs return `nil`:
/// the model is not told about its own edits.
public enum DeltaNarrator {

    /// An update is narrated only when exactly one of label or frame origin changed; anything else is generic.
    public static func narrate(
        before: CanvasObject?,
        after: CanvasObject?,
        labelFor: (String) -> String? = { _ in nil }
    ) -> String? {
        guard let effectiveAuthor = after?.author ?? before?.author else { return nil }
        guard effectiveAuthor == .user else { return nil }

        switch (before, after) {
        case (nil, nil):
            return nil
        case let (nil, .some(created)):
            return narrateCreate(created, labelFor: labelFor)
        case let (.some(deleted), nil):
            return narrateDelete(deleted)
        case let (.some(before), .some(after)):
            return narrateUpdate(before: before, after: after)
        }
    }

    /// Pairs that narrate to `nil` are dropped, leaving no stray separator.
    public static func narrateBatch(
        _ changes: [(before: CanvasObject?, after: CanvasObject?)],
        labelFor: (String) -> String? = { _ in nil }
    ) -> String? {
        let sentences = changes.compactMap { narrate(before: $0.before, after: $0.after, labelFor: labelFor) }
        guard !sentences.isEmpty else { return nil }
        return sentences.joined(separator: "; ")
    }

    // MARK: - Creation

    private static func narrateCreate(_ object: CanvasObject, labelFor: (String) -> String?) -> String {
        if object.kind == .edge, let edge = object.edge {
            let fromLabel = labelFor(edge.from) ?? edge.from
            let toLabel = labelFor(edge.to) ?? edge.to
            return "user connected \(fromLabel) to \(toLabel)"
        }
        if let kindName = kindName(object.kind), let label = object.label {
            return "user added a \(kindName) named \(label)"
        }
        return genericSentence
    }

    // MARK: - Deletion

    private static func narrateDelete(_ object: CanvasObject) -> String {
        guard let label = object.label else { return genericSentence }
        return "user removed \(label)"
    }

    // MARK: - Update

    /// `revision` and `author` are ignored: they change on every applied write.
    private static func narrateUpdate(before: CanvasObject, after: CanvasObject) -> String {
        let labelChanged = before.label != after.label
        let originChanged = before.frame.origin != after.frame.origin
        let sizeChanged = before.frame.size != after.frame.size
        let otherChanged = before.kind != after.kind
            || before.parentID != after.parentID
            || before.style != after.style
            || before.edge != after.edge
            || before.island != after.island

        if labelChanged, !originChanged, !sizeChanged, !otherChanged,
           let oldLabel = before.label, let newLabel = after.label {
            return "user relabeled \(oldLabel) to \(newLabel)"
        }

        if originChanged, !labelChanged, !sizeChanged, !otherChanged,
           let label = after.label {
            return "user moved the \(label) node"
        }

        return genericSentence
    }

    // MARK: - Shared

    private static let genericSentence = "user changed the drawing"

    /// `.edge` is narrated by its endpoints; an `.unknown` kind is not described.
    private static func kindName(_ kind: CanvasObject.Kind) -> String? {
        switch kind {
        case .node: "node"
        case .group: "group"
        case .note: "note"
        case .text: "text"
        case .island: "island"
        case .edge, .unknown: nil
        }
    }
}
