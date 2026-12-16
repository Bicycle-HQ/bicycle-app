import Base
import Foundation

extension EvidenceBundle.Anchor {
    public static let blockJournalKind = "block"

    var journalKind: String {
        switch self {
        case .session: "session"
        case .ticket: "ticket"
        case .pullRequest: "pullRequest"
        case .topic: "topic"
        case .document: "document"
        case .block: Self.blockJournalKind
        }
    }

    /// `"<islandID>#<blockID>"`: the journal row has one id column.
    var journalID: String {
        switch self {
        case let .session(id), let .ticket(id), let .pullRequest(id), let .topic(id): id
        case let .document(islandID): islandID
        case let .block(islandID, blockID): "\(islandID)#\(blockID)"
        }
    }

    /// `nil` for an unknown kind (filtered at the fold). A `"block"` id with no `#` decodes as `.document`.
    init?(kind: String, id: String) {
        switch kind {
        case "session": self = .session(id)
        case "ticket": self = .ticket(id)
        case "pullRequest": self = .pullRequest(id)
        case "topic": self = .topic(id)
        case "document": self = .document(islandID: id)
        case "block":
            guard let hash = id.firstIndex(of: "#") else {
                self = .document(islandID: id)
                return
            }
            self = .block(islandID: String(id[..<hash]), blockID: String(id[id.index(after: hash)...]))
        default: return nil
        }
    }
}

extension ComprehensionSignal {
    /// Filters by case name, not payload equality.
    public enum CaseName: String, Sendable, Equatable, CaseIterable {
        case askedAbout, chose, answered, corrected
    }

    public var caseName: CaseName {
        switch self {
        case .askedAbout: .askedAbout
        case .chose: .chose
        case .answered: .answered
        case .corrected: .corrected
        }
    }
}

/// `Outcome`, not `ComprehensionSignal`: an unknown `signalCase` from a newer producer is surfaced, not dropped.
public struct RecordedSignal: Sendable, Equatable {
    public let anchor: Anchor
    public let boardID: UUID
    public let at: Date
    public let outcome: Outcome

    public enum Outcome: Sendable, Equatable {
        case known(ComprehensionSignal)
        /// Also holds a known case whose payload fails to decode.
        case unrecognized(raw: String, detail: String?)
    }

    public init(anchor: Anchor, boardID: UUID, at: Date, outcome: Outcome) {
        self.anchor = anchor
        self.boardID = boardID
        self.at = at
        self.outcome = outcome
    }

    func matchesCaseName(_ name: ComprehensionSignal.CaseName) -> Bool {
        if case let .known(signal) = outcome { signal.caseName == name } else { false }
    }
}

public protocol SignalEventStore: Sendable {
    @discardableResult
    func append(_ event: JournalEvent) throws -> JournalEvent
    func events(boardID: UUID) throws -> [JournalEvent]
    /// `limit` bounds rows read; the anchor kind is filtered after decoding, so the caller caps the result.
    func signals(anchorKind: String, repoPath: String, limit: Int) throws -> [JournalEvent]
}

public struct PriorQuestion: Sendable, Equatable {
    public let blockID: String
    public let question: String

    public init(blockID: String, question: String) {
        self.blockID = blockID
        self.question = question
    }
}

/// A writer and query surface over the journal. `signals(...)` reads per board; `priorQuestions` is
/// repo-scoped so a question on one board reaches a reader of the same change on another.
public final class SignalLedger: Sendable {
    private let store: SignalEventStore

    public init(store: SignalEventStore) {
        self.store = store
    }

    /// `repoPath` is stored canonicalised and makes the row findable from other boards; `nil` rows are never prior questions.
    public func record(_ signal: ComprehensionSignal, anchor: Anchor, boardID: UUID,
                       repoPath: String? = nil) throws {
        let (caseName, payload): (String, SignalDetailPayload) = switch signal {
        case let .askedAbout(location):
            ("askedAbout", SignalDetailPayload(location: location))
        case let .chose(option, because):
            ("chose", SignalDetailPayload(option: option, because: because))
        case let .answered(correctly):
            ("answered", SignalDetailPayload(correctly: correctly))
        case let .corrected(what):
            ("corrected", SignalDetailPayload(what: what))
        }
        let event = JournalEvent(
            // No live session: the board id fills `sessionID` and is never read back.
            sessionID: boardID.uuidString,
            boardID: boardID,
            kind: .comprehensionSignal(anchorKind: anchor.journalKind, anchorID: anchor.journalID,
                                       signalCase: caseName, detail: Self.encode(payload),
                                       repoPath: repoPath.map(Self.canonicalRepoPath))
        )
        try store.append(event)
    }

    // MARK: - Committed guesses

    /// `question` is read off the island at click time by the caller (see `IslandGuess.question(of:in:)`).
    public func recordGuess(_ guess: IslandGuess, question: String, islandID: String,
                            runID: UUID?, boardID: UUID) throws {
        let event = JournalEvent(
            // No live session: the board id fills `sessionID`.
            sessionID: boardID.uuidString,
            boardID: boardID,
            kind: .guess(islandID: islandID, statementID: guess.statementID, question: question,
                         choice: guess.choice, correct: guess.correct, runID: runID)
        )
        try store.append(event)
    }

    /// Newest only: a second answer replaces the first.
    public func latestGuess(boardID: UUID) throws -> ComprehensionCheck.Prior? {
        for event in try store.events(boardID: boardID).reversed() {
            guard case let .guess(_, _, question, choice, correct, _) = event.kind else { continue }
            return ComprehensionCheck.Prior(question: question, choice: choice, correct: correct)
        }
        return nil
    }

    /// Stored as the question plus the island title, so "that race" is still found under its change.
    public static func askedLocation(question: String, about: String?) -> String {
        let about = (about ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return about.isEmpty ? question : question + askedAboutSeparator + about
    }

    public static func askedQuestion(in location: String) -> String {
        location.components(separatedBy: askedAboutSeparator).first ?? location
    }

    static let askedAboutSeparator = "\n§ about: "

    /// Only `.askedAbout` on `.block` anchors, one per block: answers become `<blockID>Asked`
    /// identifiers, and a duplicate is a hard error. `nil` subject returns nothing.
    public func priorQuestions(repoPath: String, subject: String?) throws -> [PriorQuestion] {
        guard let subject, !subject.isEmpty else { return [] }
        let rows = try store.signals(anchorKind: Anchor.blockJournalKind,
                                     repoPath: Self.canonicalRepoPath(repoPath),
                                     limit: Self.priorQuestionScan)
        var seen: Set<String> = []
        var out: [PriorQuestion] = []
        for row in rows {
            guard case let .comprehensionSignal(anchorKind, anchorID, signalCase, detail, _) = row.kind,
                  case let .block(_, blockID) = Anchor(kind: anchorKind, id: anchorID),
                  case let .known(.askedAbout(question)) = Self.decodeOutcome(signalCase: signalCase,
                                                                             detail: detail),
                  question.range(of: subject, options: .caseInsensitive) != nil,
                  seen.insert(blockID).inserted
            else { continue }
            out.append(PriorQuestion(blockID: blockID, question: Self.askedQuestion(in: question)))
            if out.count == Self.priorQuestionLimit { break }
        }
        return out
    }

    /// Exact SQL match, so trailing slashes and `/tmp` vs `/private/tmp` collapse to one spelling.
    /// Symlinks resolve only for paths that exist.
    public static func canonicalRepoPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Three: more becomes a document about the last reader rather than this one.
    public static let priorQuestionLimit = 3

    /// The SQL `LIMIT` before filtering; case and subject live inside the payload, so the cap above cannot be sent to the store.
    static let priorQuestionScan = 200

    public func signals(anchor: Anchor, boardID: UUID) throws -> [RecordedSignal] {
        try recordedSignals(boardID: boardID).filter { $0.anchor == anchor }
    }

    public func signals(anchor: Anchor, case name: ComprehensionSignal.CaseName, boardID: UUID) throws -> [RecordedSignal] {
        try signals(anchor: anchor, boardID: boardID).filter { $0.matchesCaseName(name) }
    }

    public func signals(case name: ComprehensionSignal.CaseName, boardID: UUID) throws -> [RecordedSignal] {
        try recordedSignals(boardID: boardID).filter { $0.matchesCaseName(name) }
    }

    /// `events(boardID:)` is oldest-first; reversed once here.
    private func recordedSignals(boardID: UUID) throws -> [RecordedSignal] {
        let events = try store.events(boardID: boardID)
        let decoded: [RecordedSignal] = events.compactMap { event in
            guard case let .comprehensionSignal(anchorKind, anchorID, signalCase, detail, _) = event.kind,
                  let anchor = Anchor(kind: anchorKind, id: anchorID) else { return nil }
            return RecordedSignal(anchor: anchor, boardID: boardID, at: event.at,
                                  outcome: Self.decodeOutcome(signalCase: signalCase, detail: detail))
        }
        return decoded.reversed()
    }

    // MARK: - Payload encoding

    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    private static func encode(_ payload: SignalDetailPayload) -> String? {
        guard let data = try? encoder.encode(payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decode(_ detail: String) -> SignalDetailPayload? {
        guard let data = detail.data(using: .utf8) else { return nil }
        return try? decoder.decode(SignalDetailPayload.self, from: data)
    }

    /// Never dropped or thrown: one bad row must not lose every row after it.
    private static func decodeOutcome(signalCase: String, detail: String?) -> RecordedSignal.Outcome {
        guard let name = ComprehensionSignal.CaseName(rawValue: signalCase) else {
            return .unrecognized(raw: signalCase, detail: detail)
        }
        let payload = detail.flatMap(decode)
        switch name {
        case .askedAbout:
            guard let location = payload?.location else { return .unrecognized(raw: signalCase, detail: detail) }
            return .known(.askedAbout(location: location))
        case .chose:
            guard let option = payload?.option else { return .unrecognized(raw: signalCase, detail: detail) }
            return .known(.chose(option: option, because: payload?.because))
        case .answered:
            guard let correctly = payload?.correctly else { return .unrecognized(raw: signalCase, detail: detail) }
            return .known(.answered(correctly: correctly))
        case .corrected:
            guard let what = payload?.what else { return .unrecognized(raw: signalCase, detail: detail) }
            return .known(.corrected(what: what))
        }
    }
}

/// A union of all case payloads, so there is one encode/decode path.
private struct SignalDetailPayload: Codable {
    var location: String?
    var option: String?
    var because: String?
    var correctly: Bool?
    var what: String?
}
