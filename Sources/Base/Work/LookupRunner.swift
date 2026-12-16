import Foundation

/// Behaviour lives in CanvasCore as `extension LookupRunner`; the value types are here.
public enum LookupRunner {}

extension LookupRunner {
    /// What an agent may report about a local dev server it started. Board, project and task identity are Canvas's.
    public struct Preview: Sendable, Equatable, Codable {
        public let url: String
        public let title: String

        public init(url: String, title: String) {
            self.url = url
            self.title = title
        }
    }

    public struct MediaIntent: Sendable, Equatable, Codable {
        public enum Kind: String, Sendable, Equatable, Codable { case none, loop, video }
        public let kind: Kind
        public let reason: String
        public let title: String
        public let summary: String
        public let narration: String?
        public let targetUnitTitles: [String]

        public init(kind: Kind, reason: String = "", title: String = "", summary: String = "",
                    narration: String? = nil, targetUnitTitles: [String] = []) {
            self.kind = kind; self.reason = reason; self.title = title; self.summary = summary
            self.narration = narration; self.targetUnitTitles = targetUnitTitles
        }
    }

    /// As written, before change targets become addresses. `.empty` when none.
    public struct ReportFields: Sendable, Equatable, Codable {
        /// A file path, URL or board element id, and why.
        public struct Change: Sendable, Equatable, Codable {
            public var target: String
            public var why: String

            public init(target: String, why: String) {
                self.target = target
                self.why = why
            }
        }

        /// Said aloud when the run finishes. Empty: `ReportBuilder` uses the first sentence of `spoken`.
        public var notice: String
        public var claims: [Decide.Claim]
        public var changes: [Change]
        public var consent: Decide.ConsentRequest?
        /// The agent's answer about a condition on the person's yes.
        public var consentCondition: ConsentConditionResult?

        public init(notice: String = "", claims: [Decide.Claim] = [], changes: [Change] = [],
                    consent: Decide.ConsentRequest? = nil, consentCondition: ConsentConditionResult? = nil) {
            self.notice = notice
            self.claims = claims
            self.changes = changes
            self.consent = consent
            self.consentCondition = consentCondition
        }

        public static let empty = ReportFields()
    }
}
