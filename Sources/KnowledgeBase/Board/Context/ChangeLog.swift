import Base
import Foundation

/// Board edits since the conversation turned to its current topic. Kept until the topic changes,
/// not on a timer: an edit still explains the picture minutes later. `cap` drops the oldest.
public struct ChangeLog: Sendable, Equatable {

    public enum Action: String, Sendable, Equatable, CaseIterable {
        case added, moved, renamed, connected, deleted
    }

    public struct Event: Sendable, Equatable {
        public var who: BoardContext.Author
        public var what: Action
        public var objectID: String
        /// `connected`: the edge's source label; `renamed`: the new label.
        public var label: String
        public var at: Date
        public var previousLabel: String?
        /// `connected`: the edge's target. `moved`: the object it now sits after, when known.
        public var relatedLabel: String?

        public init(who: BoardContext.Author, what: Action, objectID: String, label: String, at: Date,
                    previousLabel: String? = nil, relatedLabel: String? = nil) {
            self.who = who
            self.what = what
            self.objectID = objectID
            self.label = label
            self.at = at
            self.previousLabel = previousLabel
            self.relatedLabel = relatedLabel
        }
    }

    public static let defaultCap = 50

    public let cap: Int
    public private(set) var topic: String?
    public private(set) var events: [Event] = []

    public init(cap: Int = ChangeLog.defaultCap, topic: String? = nil) {
        self.cap = max(1, cap)
        self.topic = topic
    }

    public mutating func record(_ event: Event) {
        events.append(event)
        if events.count > cap {
            events.removeFirst(events.count - cap)
        }
    }

    /// The same topic (case and surrounding whitespace ignored) keeps the events.
    public mutating func topicChanged(to newTopic: String?) {
        let normalized = newTopic?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = topic?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized != current else { return }
        topic = newTopic
        events.removeAll()
    }

    // MARK: - Deriving events from a diff

    /// `nil` for anything other than the five named edits.
    public static func event(before: CanvasObject?, after: CanvasObject?, who: BoardContext.Author, at: Date,
                             labelFor: (String) -> String? = { _ in nil },
                             movedAfter: String? = nil) -> Event? {
        switch (before, after) {
        case (nil, nil):
            return nil
        case let (nil, .some(created)):
            if created.kind == .edge, let edge = created.edge {
                return Event(who: who, what: .connected, objectID: created.id,
                             label: labelFor(edge.from) ?? edge.from, at: at,
                             relatedLabel: labelFor(edge.to) ?? edge.to)
            }
            guard let label = created.label else { return nil }
            return Event(who: who, what: .added, objectID: created.id, label: label, at: at)
        case let (.some(deleted), nil):
            guard let label = deleted.label ?? deleted.edge.map({ labelFor($0.from) ?? $0.from }) else { return nil }
            return Event(who: who, what: .deleted, objectID: deleted.id, label: label, at: at)
        case let (.some(old), .some(new)):
            let labelChanged = old.label != new.label
            let originChanged = old.frame.origin != new.frame.origin
            let otherChanged = old.kind != new.kind || old.frame.size != new.frame.size
                || old.parentID != new.parentID || old.style != new.style
                || old.edge != new.edge || old.island != new.island
            guard !otherChanged else { return nil }
            if labelChanged, !originChanged, let oldLabel = old.label, let newLabel = new.label {
                return Event(who: who, what: .renamed, objectID: new.id, label: newLabel, at: at,
                             previousLabel: oldLabel)
            }
            if originChanged, !labelChanged, let label = new.label {
                return Event(who: who, what: .moved, objectID: new.id, label: label, at: at,
                             relatedLabel: movedAfter)
            }
            return nil
        }
    }

    // MARK: - Rendering

    /// The person's edits are "You …"; a model's are "I …": the voice speaks for every model.
    public static func sentence(for event: Event) -> String {
        let subject = event.who == .user ? "You" : "I"
        switch event.what {
        case .added:
            return "\(subject) added \(event.label)."
        case .moved:
            if let anchor = event.relatedLabel { return "\(subject) moved \(event.label) after \(anchor)." }
            return "\(subject) moved \(event.label)."
        case .renamed:
            return "\(subject) renamed \(event.previousLabel ?? event.label) to \(event.label)."
        case .connected:
            return "\(subject) connected \(event.label) to \(event.relatedLabel ?? "another object")."
        case .deleted:
            return "\(subject) removed \(event.label)."
        }
    }

    public var sentences: [String] { events.map(Self.sentence(for:)) }

    /// Optional fields omitted when absent; `at` is ISO 8601.
    public static func jevObject(for event: Event) -> [String: Any] {
        var object: [String: Any] = [
            "who": event.who.rawValue,
            "what": event.what.rawValue,
            "objectID": event.objectID,
            "label": event.label,
            "at": event.at.formatted(.iso8601),
        ]
        if let previous = event.previousLabel { object["previousLabel"] = previous }
        if let related = event.relatedLabel { object["relatedLabel"] = related }
        return object
    }

    public var jevEvents: [[String: Any]] { events.map(Self.jevObject(for:)) }
}
