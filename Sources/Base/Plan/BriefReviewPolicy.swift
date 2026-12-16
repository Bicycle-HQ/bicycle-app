import Foundation

// What a new work request does before it is sent, in order:
//   1. Belongs to an open brief or the request just made: edit that brief or go to that task.
//   2. The person asked to see the brief first: open it for review.
//   3. `task_specified` below its cut: open for review, send nothing, ask.
//   4. `detailed_brief` at or above its cut: open for review.
//   5. Otherwise send at once.
// An unfinished request never reaches here: Decide holds it (`TurnPlan.waitsForRest`).
// Composing a document together is a different path and never reaches here.

public struct BriefReviewSignals: Sendable, Equatable {
    public var asked: Bool
    public var unclear: Bool
    /// Nil when not asked or not answered.
    public var detailed: Double?
    /// For the trace.
    public var specified: Double?
    /// The person said the content comes next: open at once with an empty task.
    public var opensEmpty: Bool
    /// The voice model's own dispatch call; its reply did not say the hand-off.
    public var fromRankedTurn: Bool = false

    public static func rankedTurn(asked: Bool) -> BriefReviewSignals {
        var made = BriefReviewSignals(asked: asked)
        made.fromRankedTurn = true
        return made
    }

    public init(asked: Bool, unclear: Bool = false, detailed: Double? = nil, specified: Double? = nil,
                opensEmpty: Bool = false) {
        self.asked = asked
        self.opensEmpty = opensEmpty
        self.unclear = unclear
        self.detailed = detailed
        self.specified = specified
    }

    /// From the words alone.
    public init(request: String) {
        self.init(asked: BriefReviewPolicy.asksToReviewFirst(request))
    }

    // MARK: Carried on a dispatch tool call

    static let askedKey = "_brief_asked"
    static let unclearKey = "_brief_unclear"
    static let detailedKey = "_brief_detailed"
    static let specifiedKey = "_brief_specified"
    static let emptyKey = "_brief_empty"

    public var inputFields: [String: String] {
        var fields = [Self.askedKey: String(asked), Self.unclearKey: String(unclear)]
        fields[Self.detailedKey] = detailed.map { String($0) }
        fields[Self.specifiedKey] = specified.map { String($0) }
        if opensEmpty { fields[Self.emptyKey] = "true" }
        return fields
    }

    /// Nil when the call carries none (the voice model's own call).
    public init?(input: [String: String]) {
        guard let asked = input[Self.askedKey] else { return nil }
        self.init(asked: asked == "true", unclear: input[Self.unclearKey] == "true",
                  detailed: input[Self.detailedKey].flatMap(Double.init),
                  specified: input[Self.specifiedKey].flatMap(Double.init),
                  opensEmpty: input[Self.emptyKey] == "true")
    }
}

public struct BriefReviewPolicy: Sendable, Equatable, Codable {
    /// `request_finished` below this holds a spoken turn silently (`TurnPlan.waitsForRest`).
    public var finishedCut: Double
    public var detailedCut: Double
    /// Silence after an unfinished request before Bicycle answers what was said (owner's ruling: 6 s).
    public var waitSeconds: TimeInterval

    public init(finishedCut: Double, detailedCut: Double, waitSeconds: TimeInterval) {
        self.finishedCut = finishedCut
        self.detailedCut = detailedCut
        self.waitSeconds = waitSeconds
    }

    public static let shipped = BriefReviewPolicy(finishedCut: 0.5, detailedCut: 0.6, waitSeconds: 6)

    /// Dev page range.
    public static let waitRange: ClosedRange<Double> = 1...10

    public enum Reason: String, Sendable, Equatable {
        case asked
        case unclear
        case detailed
    }

    public enum Decision: Sendable, Equatable {
        case open(Reason)
        case send

        public var opens: Bool {
            if case .open = self { return true }
            return false
        }

        public var outcome: String {
            switch self {
            case .open(.unclear): "question"
            case .open(.asked), .open(.detailed): "review"
            case .send: "send"
            }
        }
    }

    public func decide(_ signals: BriefReviewSignals) -> Decision {
        if signals.asked { return .open(.asked) }
        if signals.unclear { return .open(.unclear) }
        if let detailed = signals.detailed, detailed >= detailedCut { return .open(.detailed) }
        return .send
    }

    /// `attach`: `surface`, `task` or `none`.
    public static func traceLine(outcome: String, _ signals: BriefReviewSignals, attach: String = "none") -> String {
        func score(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "unanswered" }
        return "brief decision outcome=\(outcome)"
            + " detailed=\(score(signals.detailed)) specified=\(score(signals.specified))"
            + " asked=\(signals.asked) attach=\(attach)"
    }

    /// English only, like the other word rules; Jev's `turn_kind` covers the rest.
    static let reviewFirstPhrases = [
        "brief first", "see the brief", "show me the brief before", "first show me the brief",
        "first show the brief", "review the brief", "check the brief",
        "open the brief", "before sending", "before you send", "before it goes", "before it's sent",
        "don't send yet", "do not send yet", "don't send it yet", "don't send that yet", "not send it yet",
    ] + writeBriefPhrases

    /// A review first only when an agent is in play: "draft a brief for the motion" is a document.
    static let writeBriefPhrases = ["write a brief", "write the brief", "draft a brief", "draft the brief"]

    public static func asksToReviewFirst(_ text: String) -> Bool {
        !matched(text, reviewFirstPhrases).isEmpty
    }

    private static func matched(_ text: String, _ phrases: [String]) -> [String] {
        let words = " " + text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }.joined(separator: " ") + " "
        return phrases.filter { words.contains(" \($0) ") }
    }
}
