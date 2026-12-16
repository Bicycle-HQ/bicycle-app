import Base
import Runtime
import KnowledgeBase
import Foundation

/// One dispatched turn's persisted outcome. Caller strings are capped at construction;
/// `cappedToLimit()` bounds the whole record at save, since `state` can still change after.
public struct OutcomeCard: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let sessionID: String
    /// `event.cwd` at `begin()`, kept on the card so a fact write can be replayed at any launch. Empty when unknown.
    /// Never truncated: it is a path, and a shortened path is useless.
    public let repoPath: String
    public var sessionName: String
    public let briefExcerpt: String
    public let window: TurnWindow
    public let dispatchedAt: Date
    public let stoppedAt: Date
    public var resolvedAt: Date?
    public var state: State
    /// Sticky once any string was shortened.
    public var truncated: Bool
    /// Stamped when the `.ready` digest is in the fact store; `loadFromDisk()` replays `.ready` cards where this is nil.
    public var factsRecordedAt: Date?

    /// Set by `CanvasStore` past `maxUnconfirmedRetained`, so a broken fact store cannot become an unbounded retry queue.
    public var factsAbandonedAt: Date?

    /// Kept on the card because launch replay has only the card. `nil` for sessions without a board and for older cards.
    public let boardID: UUID?

    /// Terminal cases stay distinct because the UI renders each differently.
    public enum State: Codable, Sendable, Equatable {
        case extracting
        case ready(Digest)
        case failed(ExtractionFailure)
        case interrupted(String)
    }

    public enum Limits {
        static let briefExcerpt = 512
        static let sessionName = 128
        static let transcriptPath = 1024
        static let reason = 512
        static let stderr = 1024
        static let serialized = 8 * 1024
        /// Enforced by `DigestExtractor` at parse, not by `cappedToLimit()`: shrinking an op later would change the write.
        /// Sized so a card with full ops still fits `serialized`.
        static let metadataOps = 12
        static let metadataOpSource = 1024
        static let metadataOpID = 64
    }

    public init(
        id: UUID = UUID(),
        sessionID: String,
        repoPath: String,
        sessionName: String,
        briefExcerpt: String,
        window: TurnWindow,
        dispatchedAt: Date,
        stoppedAt: Date,
        resolvedAt: Date? = nil,
        state: State = .extracting,
        truncated: Bool = false,
        factsRecordedAt: Date? = nil,
        factsAbandonedAt: Date? = nil,
        boardID: UUID? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.repoPath = repoPath
        self.factsRecordedAt = factsRecordedAt
        self.factsAbandonedAt = factsAbandonedAt
        self.boardID = boardID

        let (cappedName, nameTruncated) = Self.truncateTracking(sessionName, to: Limits.sessionName)
        self.sessionName = cappedName

        let (cappedExcerpt, excerptTruncated) = Self.truncateTracking(briefExcerpt, to: Limits.briefExcerpt)
        self.briefExcerpt = cappedExcerpt

        let (cappedPath, pathTruncated) = Self.truncateTracking(window.transcriptPath, to: Limits.transcriptPath)
        if pathTruncated {
            self.window = TurnWindow(
                transcriptPath: cappedPath,
                startOffset: window.startOffset,
                endOffset: window.endOffset,
                rootUUID: window.rootUUID,
                promptID: window.promptID
            )
        } else {
            self.window = window
        }

        self.dispatchedAt = dispatchedAt
        self.stoppedAt = stoppedAt
        self.resolvedAt = resolvedAt

        let (cappedState, stateTruncated) = Self.cappingConstructionTimeStrings(in: state)
        self.state = cappedState

        self.truncated = truncated || nameTruncated || excerptTruncated || pathTruncated || stateTruncated
    }

    // MARK: - Decoding

    private enum CodingKeys: String, CodingKey {
        case id, sessionID, repoPath, sessionName, briefExcerpt, window
        case dispatchedAt, stoppedAt, resolvedAt, state, truncated
        case factsRecordedAt, factsAbandonedAt, boardID
    }

    /// Hand-written so older cards without `repoPath` still decode; it decodes as empty.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        sessionID = try container.decode(String.self, forKey: .sessionID)
        repoPath = try container.decodeIfPresent(String.self, forKey: .repoPath) ?? ""
        sessionName = try container.decode(String.self, forKey: .sessionName)
        briefExcerpt = try container.decode(String.self, forKey: .briefExcerpt)
        window = try container.decode(TurnWindow.self, forKey: .window)
        dispatchedAt = try container.decode(Date.self, forKey: .dispatchedAt)
        stoppedAt = try container.decode(Date.self, forKey: .stoppedAt)
        resolvedAt = try container.decodeIfPresent(Date.self, forKey: .resolvedAt)
        state = try container.decode(State.self, forKey: .state)
        truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        factsRecordedAt = try container.decodeIfPresent(Date.self, forKey: .factsRecordedAt)
        factsAbandonedAt = try container.decodeIfPresent(Date.self, forKey: .factsAbandonedAt)
        boardID = try container.decodeIfPresent(UUID.self, forKey: .boardID)
    }

    /// No truncation: callers already computed the exact strings.
    private init(
        rebuilding id: UUID,
        sessionID: String,
        repoPath: String,
        sessionName: String,
        briefExcerpt: String,
        window: TurnWindow,
        dispatchedAt: Date,
        stoppedAt: Date,
        resolvedAt: Date?,
        state: State,
        truncated: Bool,
        factsRecordedAt: Date?,
        factsAbandonedAt: Date?,
        boardID: UUID?
    ) {
        self.id = id
        self.sessionID = sessionID
        self.repoPath = repoPath
        self.sessionName = sessionName
        self.briefExcerpt = briefExcerpt
        self.window = window
        self.dispatchedAt = dispatchedAt
        self.stoppedAt = stoppedAt
        self.resolvedAt = resolvedAt
        self.state = state
        self.truncated = truncated
        self.factsRecordedAt = factsRecordedAt
        self.factsAbandonedAt = factsAbandonedAt
        self.boardID = boardID
    }

    // MARK: - Computed

    public var dispatchToStop: TimeInterval {
        stoppedAt.timeIntervalSince(dispatchedAt)
    }

    /// `nil` until `resolvedAt` is stamped.
    public var stopToDigest: TimeInterval? {
        guard let resolvedAt else { return nil }
        return resolvedAt.timeIntervalSince(stoppedAt)
    }

    public var isTerminal: Bool {
        switch state {
        case .extracting: return false
        case .ready, .failed, .interrupted: return true
        }
    }

    public var canRetry: Bool {
        switch state {
        case .failed, .interrupted: return true
        case .extracting, .ready: return false
        }
    }

    /// Only `.completed` with verified evidence is a green check.
    public var isCleanSuccess: Bool {
        guard case let .ready(digest) = state else { return false }
        return digest.completionStatus == .completed && digest.verificationStatus == .verifiedByEvidence
    }

    // MARK: - Capping to the on-disk budget

    /// Halves the longest string in priority order until under `Limits.serialized`; never below `shrinkFloor`, so it terminates.
    /// Falls back to `compactFallback`, which keeps metadata ops and so may stay over budget on purpose.
    public func cappedToLimit() -> OutcomeCard {
        guard let originalSize = try? Self.encodedSize(self), originalSize > Limits.serialized else {
            return self
        }

        var sessionName = self.sessionName
        var briefExcerpt = self.briefExcerpt
        var transcriptPath = window.transcriptPath
        var state = self.state
        var didTruncate = self.truncated

        func snapshot() -> OutcomeCard {
            let currentWindow: TurnWindow
            if transcriptPath == window.transcriptPath {
                currentWindow = window
            } else {
                currentWindow = TurnWindow(
                    transcriptPath: transcriptPath,
                    startOffset: window.startOffset,
                    endOffset: window.endOffset,
                    rootUUID: window.rootUUID,
                    promptID: window.promptID
                )
            }
            return OutcomeCard(
                rebuilding: id,
                sessionID: sessionID,
                repoPath: repoPath,
                sessionName: sessionName,
                briefExcerpt: briefExcerpt,
                window: currentWindow,
                dispatchedAt: dispatchedAt,
                stoppedAt: stoppedAt,
                resolvedAt: resolvedAt,
                state: state,
                truncated: didTruncate,
                factsRecordedAt: factsRecordedAt,
                factsAbandonedAt: factsAbandonedAt,
                boardID: boardID
            )
        }

        while true {
            let size = (try? Self.encodedSize(snapshot())) ?? Int.max
            guard size > Limits.serialized else { return snapshot() }

            if Self.shrinkStep(
                state: &state,
                briefExcerpt: &briefExcerpt,
                sessionName: &sessionName,
                transcriptPath: &transcriptPath
            ) {
                didTruncate = true
                continue
            }

            // Every category is floored and the card is still over budget.
            return Self.compactFallback(from: snapshot())
        }
    }

    private static func shrinkStep(
        state: inout State,
        briefExcerpt: inout String,
        sessionName: inout String,
        transcriptPath: inout String
    ) -> Bool {
        if case let .ready(digest) = state {
            if let shrunk = shrinkLongestDigestArrayElement(digest) {
                state = .ready(shrunk)
                return true
            }
            if let shrunk = halved(digest.verification, floor: shrinkFloor) {
                state = .ready(Self.rebuilding(digest, verification: shrunk))
                return true
            }
            if let shrunk = halved(digest.summary, floor: shrinkFloor) {
                state = .ready(Self.rebuilding(digest, summary: shrunk))
                return true
            }
        }

        if case let .failed(failure) = state, let shrunk = shrinkLongestFailureString(failure) {
            state = .failed(shrunk)
            return true
        }

        if let shrunk = halved(briefExcerpt, floor: shrinkFloor) {
            briefExcerpt = shrunk
            return true
        }

        if let shrunk = halved(sessionName, floor: shrinkFloor) {
            sessionName = shrunk
            return true
        }

        if let shrunk = halved(transcriptPath, floor: shrinkFloor) {
            transcriptPath = shrunk
            return true
        }

        return false
    }

    private static func shrinkLongestDigestArrayElement(_ digest: Digest) -> Digest? {
        // Each rebuild must pass `metadataOps`/`metadataOpIssues` through, or `Digest.init` defaults them to `[]`.
        var candidates: [(text: String, rebuild: (String) -> Digest)] = []

        let arrays: [[String]] = [
            digest.changes, digest.nextSteps, digest.blockers, digest.evidence, digest.evidenceUnverified,
        ]
        for (arrayIndex, array) in arrays.enumerated() {
            for (elementIndex, element) in array.enumerated() {
                candidates.append((element, { shrunk in
                    var changes = digest.changes
                    var nextSteps = digest.nextSteps
                    var blockers = digest.blockers
                    var evidence = digest.evidence
                    var evidenceUnverified = digest.evidenceUnverified
                    switch arrayIndex {
                    case 0: changes[elementIndex] = shrunk
                    case 1: nextSteps[elementIndex] = shrunk
                    case 2: blockers[elementIndex] = shrunk
                    case 3: evidence[elementIndex] = shrunk
                    default: evidenceUnverified[elementIndex] = shrunk
                    }
                    return Digest(
                        summary: digest.summary,
                        changes: changes,
                        verification: digest.verification,
                        nextSteps: nextSteps,
                        blockers: blockers,
                        completionStatus: digest.completionStatus,
                        verificationStatus: digest.verificationStatus,
                        evidence: evidence,
                        evidenceUnverified: evidenceUnverified,
                        metadataOps: digest.metadataOps,
                        metadataOpIssues: digest.metadataOpIssues
                    )
                }))
            }
        }

        // `metadataOps` and `metadataOpIssues` must stay out of this list: the card is the replay record,
        // so shortening an op would replay a different fact. `DigestExtractor` caps them at parse instead.

        var bestLength = shrinkFloor
        var chosen: (text: String, rebuild: (String) -> Digest)?
        for candidate in candidates where candidate.text.count > bestLength {
            bestLength = candidate.text.count
            chosen = candidate
        }
        guard let chosen, let shrunkElement = halved(chosen.text, floor: shrinkFloor) else {
            return nil
        }

        return chosen.rebuild(shrunkElement)
    }

    private static func rebuilding(_ digest: Digest, summary: String) -> Digest {
        Digest(
            summary: summary,
            changes: digest.changes,
            verification: digest.verification,
            nextSteps: digest.nextSteps,
            blockers: digest.blockers,
            completionStatus: digest.completionStatus,
            verificationStatus: digest.verificationStatus,
            evidence: digest.evidence,
            evidenceUnverified: digest.evidenceUnverified,
            metadataOps: digest.metadataOps,
            metadataOpIssues: digest.metadataOpIssues
        )
    }

    private static func rebuilding(_ digest: Digest, verification: String) -> Digest {
        Digest(
            summary: digest.summary,
            changes: digest.changes,
            verification: verification,
            nextSteps: digest.nextSteps,
            blockers: digest.blockers,
            completionStatus: digest.completionStatus,
            verificationStatus: digest.verificationStatus,
            evidence: digest.evidence,
            evidenceUnverified: digest.evidenceUnverified,
            metadataOps: digest.metadataOps,
            metadataOpIssues: digest.metadataOpIssues
        )
    }

    private static func rebuilding(_ digest: Digest, metadataOps: [MetadataOp]) -> Digest {
        Digest(
            summary: digest.summary,
            changes: digest.changes,
            verification: digest.verification,
            nextSteps: digest.nextSteps,
            blockers: digest.blockers,
            completionStatus: digest.completionStatus,
            verificationStatus: digest.verificationStatus,
            evidence: digest.evidence,
            evidenceUnverified: digest.evidenceUnverified,
            metadataOps: metadataOps,
            metadataOpIssues: digest.metadataOpIssues
        )
    }

    private static func rebuilding(_ digest: Digest, metadataOpIssues: [String]) -> Digest {
        Digest(
            summary: digest.summary,
            changes: digest.changes,
            verification: digest.verification,
            nextSteps: digest.nextSteps,
            blockers: digest.blockers,
            completionStatus: digest.completionStatus,
            verificationStatus: digest.verificationStatus,
            evidence: digest.evidence,
            evidenceUnverified: digest.evidenceUnverified,
            metadataOps: digest.metadataOps,
            metadataOpIssues: metadataOpIssues
        )
    }

    private static func shrinkLongestFailureString(_ failure: ExtractionFailure) -> ExtractionFailure? {
        switch failure {
        case .binaryNotFound, .timedOut, .incompleteOutput:
            return nil
        case let .launchFailed(detail):
            return halved(detail, floor: shrinkFloor).map { .launchFailed($0) }
        case let .commandFailed(status, stderr):
            return halved(stderr, floor: shrinkFloor).map { .commandFailed(status: status, stderr: $0) }
        case let .envelopeUnparseable(snippet):
            return halved(snippet, floor: shrinkFloor).map { .envelopeUnparseable($0) }
        case let .payloadIncomplete(missing):
            guard let (index, longest) = missing.enumerated().max(by: { $0.element.count < $1.element.count }),
                  let shrunk = halved(longest, floor: shrinkFloor) else {
                return nil
            }
            var newMissing = missing
            newMissing[index] = shrunk
            return .payloadIncomplete(missing: newMissing)
        case let .transcriptUnreadable(path, detail):
            if path.count >= detail.count, let shrunkPath = halved(path, floor: shrinkFloor) {
                return .transcriptUnreadable(path: shrunkPath, detail: detail)
            }
            return halved(detail, floor: shrinkFloor).map { .transcriptUnreadable(path: path, detail: $0) }
        case let .transcriptEmpty(path):
            return halved(path, floor: shrinkFloor).map { .transcriptEmpty(path: $0) }
        case let .sourceWindowLost(path, detail):
            if path.count >= detail.count, let shrunkPath = halved(path, floor: shrinkFloor) {
                return .sourceWindowLost(path: shrunkPath, detail: detail)
            }
            return halved(detail, floor: shrinkFloor).map { .sourceWindowLost(path: path, detail: $0) }
        case let .notPersisted(detail):
            return halved(detail, floor: shrinkFloor).map { .notPersisted($0) }
        }
    }

    /// Replaces prose with placeholders but keeps `metadataOps`/`metadataOpIssues`, the only record of a dispatched write.
    private static func compactFallback(from card: OutcomeCard) -> OutcomeCard {
        let fallbackState: State
        switch card.state {
        case .extracting:
            fallbackState = .extracting
        case let .ready(digest):
            fallbackState = .ready(Digest(
                summary: fallbackText,
                changes: [fallbackText],
                verification: fallbackText,
                nextSteps: [fallbackText],
                blockers: [fallbackText],
                completionStatus: digest.completionStatus,
                verificationStatus: digest.verificationStatus,
                evidence: [fallbackText],
                evidenceUnverified: [],
                // Carried through: the fallback gives up on prose, never on a fact write.
                metadataOps: digest.metadataOps,
                metadataOpIssues: digest.metadataOpIssues
            ))
        case let .failed(failure):
            fallbackState = .failed(fallbackFailure(failure))
        case .interrupted:
            fallbackState = .interrupted(fallbackText)
        }

        return OutcomeCard(
            rebuilding: card.id,
            sessionID: card.sessionID,
            repoPath: card.repoPath,
            sessionName: fallbackText,
            briefExcerpt: fallbackText,
            window: card.window,
            dispatchedAt: card.dispatchedAt,
            stoppedAt: card.stoppedAt,
            resolvedAt: card.resolvedAt,
            state: fallbackState,
            truncated: true,
            factsRecordedAt: card.factsRecordedAt,
            factsAbandonedAt: card.factsAbandonedAt,
            boardID: card.boardID
        )
    }

    /// Keeps the case and non-string payloads so the failure kind stays recognisable.
    private static func fallbackFailure(_ failure: ExtractionFailure) -> ExtractionFailure {
        switch failure {
        case .binaryNotFound:
            return .binaryNotFound
        case .launchFailed:
            return .launchFailed(fallbackText)
        case let .commandFailed(status, _):
            return .commandFailed(status: status, stderr: fallbackText)
        case let .timedOut(seconds):
            return .timedOut(seconds: seconds)
        case .incompleteOutput:
            return .incompleteOutput
        case .envelopeUnparseable:
            return .envelopeUnparseable(fallbackText)
        case .payloadIncomplete:
            return .payloadIncomplete(missing: [fallbackText])
        case .transcriptUnreadable:
            return .transcriptUnreadable(path: fallbackText, detail: fallbackText)
        case .transcriptEmpty:
            return .transcriptEmpty(path: fallbackText)
        case .sourceWindowLost:
            return .sourceWindowLost(path: fallbackText, detail: fallbackText)
        case .notPersisted:
            return .notPersisted(fallbackText)
        }
    }

    // MARK: - String bounding primitives

    private static let truncationMarker = "… (truncated)"

    private static let shrinkFloor = 24

    /// Internal so a test can assert the fallback was taken.
    static let fallbackText = "(card too large to store)"

    /// Adds `truncationMarker` only when it cut; near the floor the marker itself may be cut.
    private static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        guard limit > 0 else { return "" }
        guard limit > truncationMarker.count else {
            return String(truncationMarker.prefix(limit))
        }
        let keep = limit - truncationMarker.count
        return String(text.prefix(keep)) + truncationMarker
    }

    private static func truncateTracking(_ text: String, to limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        return (truncate(text, to: limit), true)
    }

    /// `nil` at the floor, which tells `shrinkStep` to move on.
    private static func halved(_ text: String, floor: Int) -> String? {
        guard text.count > floor else { return nil }
        let target = max(floor, text.count / 2)
        return truncate(text, to: target)
    }

    // MARK: - Construction-time state capping

    private static func cappingConstructionTimeStrings(in state: State) -> (State, Bool) {
        switch state {
        case .extracting, .ready:
            // Digest prose is bounded only by `cappedToLimit()` at save.
            return (state, false)
        case let .interrupted(reason):
            let (capped, wasTruncated) = truncateTracking(reason, to: Limits.reason)
            return (.interrupted(capped), wasTruncated)
        case let .failed(failure):
            let (capped, wasTruncated) = cappingConstructionTimeStrings(in: failure)
            return (.failed(capped), wasTruncated)
        }
    }

    private static func cappingConstructionTimeStrings(in failure: ExtractionFailure) -> (ExtractionFailure, Bool) {
        switch failure {
        case .binaryNotFound, .timedOut, .incompleteOutput:
            return (failure, false)
        case let .launchFailed(detail):
            let (c, t) = truncateTracking(detail, to: Limits.reason)
            return (.launchFailed(c), t)
        case let .commandFailed(status, stderr):
            let (c, t) = truncateTracking(stderr, to: Limits.stderr)
            return (.commandFailed(status: status, stderr: c), t)
        case let .envelopeUnparseable(snippet):
            let (c, t) = truncateTracking(snippet, to: Limits.reason)
            return (.envelopeUnparseable(c), t)
        case let .payloadIncomplete(missing):
            var anyTruncated = false
            let capped = missing.map { field -> String in
                let (c, t) = truncateTracking(field, to: Limits.reason)
                anyTruncated = anyTruncated || t
                return c
            }
            return (.payloadIncomplete(missing: capped), anyTruncated)
        case let .transcriptUnreadable(path, detail):
            let (cp, tp) = truncateTracking(path, to: Limits.transcriptPath)
            let (cd, td) = truncateTracking(detail, to: Limits.reason)
            return (.transcriptUnreadable(path: cp, detail: cd), tp || td)
        case let .transcriptEmpty(path):
            let (cp, tp) = truncateTracking(path, to: Limits.transcriptPath)
            return (.transcriptEmpty(path: cp), tp)
        case let .sourceWindowLost(path, detail):
            let (cp, tp) = truncateTracking(path, to: Limits.transcriptPath)
            let (cd, td) = truncateTracking(detail, to: Limits.reason)
            return (.sourceWindowLost(path: cp, detail: cd), tp || td)
        case let .notPersisted(detail):
            let (c, t) = truncateTracking(detail, to: Limits.reason)
            return (.notPersisted(c), t)
        }
    }

    private static func encodedSize(_ card: OutcomeCard) throws -> Int {
        try JSONEncoder().encode(card).count
    }

    // MARK: - The header line

    /// The register matters: a greeting styled as a warning teaches people to ignore warnings.
    public enum HeaderLine: Sendable, Equatable {
        case none
        case note(String)
        case warning(String)
    }

    /// Lives here, not in the view, so it can be tested.
    /// "Nothing was asked" needs `.unknown` and `reportsNoChanges`; `.partial` and `.failed` keep the warning.
    public static func headerLine(for digest: Digest) -> HeaderLine {
        if digest.completionStatus == .completed, digest.verificationStatus == .verifiedByEvidence {
            return .none
        }
        if digest.completionStatus == .unknown, digest.reportsNoChanges {
            return .note("Nothing was asked — no work to verify.")
        }
        // Success claimed without transcript evidence must not read as a quiet "done".
        if digest.completionStatus == .completed {
            return .warning("Reported complete, but the transcript shows no evidence it was verified.")
        }
        let completion = humanize(digest.completionStatus.rawValue)
        if digest.verificationStatus == .verifiedByEvidence {
            return .warning("Reported \(completion) — verified against the transcript.")
        }
        return .warning("Reported \(completion), \(humanize(digest.verificationStatus.rawValue)).")
    }

    // MARK: - Activity line

    /// Built only from structured status, never digest prose; newlines stripped to keep one line.
    public static func activityLine(for card: OutcomeCard) -> String {
        let line: String
        switch card.state {
        case .extracting:
            // No duration: extraction time depends on the model, the turn's size and the machine.
            line = "Reading back what the agent did… (this may take a few moments)"
        case let .ready(digest):
            let suffix = card.stopToDigest.map { String(format: " in %.1fs", $0) } ?? ""
            if card.isCleanSuccess {
                line = "Done, verified\(suffix)"
            } else {
                line = "Done — \(humanize(digest.completionStatus.rawValue)), "
                    + "\(humanize(digest.verificationStatus.rawValue))\(suffix)"
            }
        case let .failed(failure):
            line = "Failed — \(failure.activityLabel)"
        case let .interrupted(reason):
            line = "Interrupted — \(reason)"
        }
        return line
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func humanize(_ rawValue: String) -> String {
        rawValue.replacingOccurrences(of: "_", with: " ")
    }
}

extension ExtractionFailure {
    /// A fixed label; `errorDescription` can carry a long payload.
    fileprivate var activityLabel: String {
        switch self {
        case .binaryNotFound: return "no claude binary found"
        case .launchFailed: return "could not launch"
        case .commandFailed: return "command failed"
        case .timedOut: return "timed out"
        case .incompleteOutput: return "output was incomplete"
        case .envelopeUnparseable: return "unparseable response"
        case .payloadIncomplete: return "incomplete response"
        case .transcriptUnreadable: return "transcript unreadable"
        case .transcriptEmpty: return "nothing to extract"
        case .sourceWindowLost: return "source turn no longer available"
        case .notPersisted: return "could not be saved"
        }
    }
}
