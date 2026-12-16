import Foundation

/// After-action summary of one turn, from the flattened trajectory via a local `claude -p` call.
/// `evidenceUnverified` is filled by Canvas: citations not found in the trajectory.
public struct Digest: Codable, Sendable, Equatable {
    public let summary: String
    public let changes: [String]
    public let verification: String
    public let nextSteps: [String]
    public let blockers: [String]
    public let completionStatus: CompletionStatus
    /// `verifyEvidence` may downgrade `.verifiedByEvidence` to `.claimedWithoutEvidence`; the only model field Canvas rewrites.
    public var verificationStatus: VerificationStatus
    public let evidence: [String]
    public var evidenceUnverified: [String]
    /// Project-memory edits proposed on the same model call. Decodes `?? []` so older cards still decode.
    public let metadataOps: [MetadataOp]
    /// Diagnostics for malformed `metadata_ops` elements, produced by `parseDigest` (not the model).
    public let metadataOpIssues: [String]

    enum CodingKeys: String, CodingKey {
        case summary
        case changes
        case verification
        case nextSteps = "next_steps"
        case blockers
        case completionStatus = "completion_status"
        case verificationStatus = "verification_status"
        case evidence
        case evidenceUnverified
        case metadataOps = "metadata_ops"
        case metadataOpIssues = "metadata_op_issues"
    }

    public init(
        summary: String,
        changes: [String],
        verification: String,
        nextSteps: [String],
        blockers: [String],
        completionStatus: CompletionStatus,
        verificationStatus: VerificationStatus,
        evidence: [String],
        evidenceUnverified: [String] = [],
        metadataOps: [MetadataOp] = [],
        metadataOpIssues: [String] = []
    ) {
        self.summary = summary
        self.changes = changes
        self.verification = verification
        self.nextSteps = nextSteps
        self.blockers = blockers
        self.completionStatus = completionStatus
        self.verificationStatus = verificationStatus
        self.evidence = evidence
        self.evidenceUnverified = evidenceUnverified
        self.metadataOps = metadataOps
        self.metadataOpIssues = metadataOpIssues
    }

    /// The three Canvas-side lists decode `?? []`: the model's envelope does not carry them.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        summary = try container.decode(String.self, forKey: .summary)
        changes = try container.decode([String].self, forKey: .changes)
        verification = try container.decode(String.self, forKey: .verification)
        nextSteps = try container.decode([String].self, forKey: .nextSteps)
        blockers = try container.decode([String].self, forKey: .blockers)
        completionStatus = try container.decode(CompletionStatus.self, forKey: .completionStatus)
        verificationStatus = try container.decode(VerificationStatus.self, forKey: .verificationStatus)
        evidence = try container.decode([String].self, forKey: .evidence)
        evidenceUnverified = try container.decodeIfPresent([String].self, forKey: .evidenceUnverified) ?? []
        metadataOps = try container.decodeIfPresent([MetadataOp].self, forKey: .metadataOps) ?? []
        metadataOpIssues = try container.decodeIfPresent([String].self, forKey: .metadataOpIssues) ?? []
    }
}

extension Digest {

    /// "None" arrives as prose. Matches the first word only; a wider match would read real prose as absence.
    public static func statesNothing(_ entry: String) -> Bool {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        if trimmed.hasPrefix("n/a") { return true }
        return ["no", "none", "nothing"].contains(String(trimmed.prefix { $0.isLetter }))
    }

    /// Also true for an empty `changes`, which only a hand-built digest can have.
    public var reportsNoChanges: Bool { changes.allSatisfy(Self.statesNothing) }

    /// `nil` when the list only says there were none.
    public var firstRealBlocker: String? {
        blockers.first { !Self.statesNothing($0) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The model's characterisation of the outcome. `.completed` with `.claimedWithoutEvidence` is the case to catch.
public enum CompletionStatus: String, Codable, Sendable {
    case completed
    case partial
    case failed
    case interrupted
    case unknown
}

/// Established by Canvas, not claimed by the model.
public enum VerificationStatus: String, Codable, Sendable {
    case verifiedByEvidence = "verified_by_evidence"
    case claimedWithoutEvidence = "claimed_without_evidence"
    case notVerified = "not_verified"
}

/// Distinct cases on purpose, so a `.failed` card names its specific cause.
public enum ExtractionFailure: Error, Codable, Sendable, Equatable, LocalizedError {
    /// Neither `Options.commandOverride` nor any candidate binary resolved to an executable.
    case binaryNotFound
    case launchFailed(String)
    /// `stderr` verbatim, capped at 1024 bytes, so a CLI incompatibility is recognisable on the card.
    case commandFailed(status: Int32, stderr: String)
    case timedOut(seconds: Double)
    /// See `ProcessRunner.RunError.incompleteOutput`.
    case incompleteOutput
    /// No `structured_output` or JSON `result` in stdout. Carries the first 200 characters.
    case envelopeUnparseable(String)
    /// Required fields missing, empty, or (status enums) unrecognised. `missing` names each.
    case payloadIncomplete(missing: [String])
    case transcriptUnreadable(path: String, detail: String)
    /// Opened fine but nothing survived flattening: a quiet turn, not a broken read.
    case transcriptEmpty(path: String)
    /// The transcript no longer matches the `TurnWindow` (truncated, compacted, rotated, rewritten).
    case sourceWindowLost(path: String, detail: String)
    /// Never returned by `extract`; `OutcomeCoordinator` uses it to give a store failure its own card state.
    case notPersisted(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Could not find a `claude` executable to run the extraction."
        case let .launchFailed(detail):
            return "Failed to launch the extraction process: \(detail)"
        case let .commandFailed(status, stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "The extraction process exited with status \(status)." + (trimmed.isEmpty ? "" : " \(trimmed)")
        case let .timedOut(seconds):
            return "The extraction did not finish within \(Int(seconds))s and was terminated."
        case .incompleteOutput:
            return "The extraction process exited before its output was fully read."
        case let .envelopeUnparseable(snippet):
            return "Could not parse the extraction response: \(snippet)"
        case let .payloadIncomplete(missing):
            return "The extraction response was missing required fields: \(missing.joined(separator: ", "))"
        case let .transcriptUnreadable(path, detail):
            return "Could not read the transcript at \(path): \(detail)"
        case let .transcriptEmpty(path):
            return "This turn's transcript window in \(path) had nothing to extract — every record in range was meta, or empty once system-reminder text and thinking blocks were removed."
        case let .sourceWindowLost(path, detail):
            return "The recorded transcript window in \(path) is no longer valid: \(detail)"
        case let .notPersisted(detail):
            return "This card could not be saved: \(detail)"
        }
    }
}
