import Foundation

// The types an agent's result and the person's edits come back as; every event enters `Decide.plan(.event)` like a turn.

/// Consent comes only from the agent asking; every tool stays auto-allowed.
public enum Effect: Sendable, Equatable, Hashable {
    case send
    case pay
    case delete
    case publish
    /// In a few words ("force-push to main").
    case other(String)

    /// A short noun phrase for the spoken question and the message back to the agent.
    public var spoken: String {
        switch self {
        case .send: "sending it"
        case .pay: "the payment"
        case .delete: "deleting it"
        case .publish: "publishing it"
        case let .other(text): text
        }
    }
}

extension Decide {

    /// With where it was learned, when the agent says.
    public struct Claim: Sendable, Equatable, Codable {
        public var text: String
        /// A file path, a URL, or `nil`.
        public var source: String?

        public init(text: String, source: String? = nil) {
            self.text = text
            self.source = source
        }
    }

    /// An agent that needs a yes ends its run with this on its report instead of doing the action.
    public struct ConsentRequest: Sendable, Equatable, Codable {
        public var effect: Effect
        /// As the person hears it.
        public var question: String

        public init(effect: Effect, question: String) {
            self.effect = effect
            self.question = question
        }
    }

    public enum ChangeKind: Sendable, Equatable {
        public enum Element: String, Sendable, Equatable {
            case node
            case edge
        }

        case added(Element)
        case deleted(Element)
        case movedIntoGroup
        case movedOutOfGroup
        /// Group membership unchanged.
        case moved(small: Bool)
        case resized
        case restyled
        case renamed
        /// Connects different ends now.
        case rewired

        /// A move that keeps group membership, a resize or a restyle does not change meaning.
        public var isMeaningChanging: Bool {
            switch self {
            case .added, .deleted, .movedIntoGroup, .movedOutOfGroup, .renamed, .rewired: true
            case .moved, .resized, .restyled: false
            }
        }
    }

    public enum NoticeKind: String, Sendable, Equatable, Hashable, CaseIterable {
        case agentFinished
        case agentFailed
        case consent
        case edit
        case alert
    }

    /// Like `JevThresholds`: shipped urgencies, and a stored set that applies only in dev mode.
    public struct EventUrgencyDefaults: Sendable, Equatable {
        public var urgencies: [NoticeKind: Urgency]

        public init(urgencies: [NoticeKind: Urgency]) {
            self.urgencies = urgencies
        }

        // An alert interrupts; everything else waits for a pause.
        public static let shipped = EventUrgencyDefaults(urgencies: [
            .agentFinished: .waitForPause,
            .agentFailed: .waitForPause,
            .consent: .waitForPause,
            .edit: .waitForPause,
            .alert: .interrupt,
        ])

        /// The stored ones while dev mode is on, else the shipped ones.
        public static func effective(devModeOn: Bool, stored: EventUrgencyDefaults) -> EventUrgencyDefaults {
            devModeOn ? stored : .shipped
        }

        /// The shipped one when this set has none.
        public func urgency(for kind: NoticeKind) -> Urgency {
            urgencies[kind] ?? Self.shipped.urgencies[kind] ?? .waitForPause
        }

        public static func urgency(for kind: NoticeKind, overrides: [NoticeKind: Urgency] = [:]) -> Urgency {
            overrides[kind] ?? shipped.urgency(for: kind)
        }
    }
}
