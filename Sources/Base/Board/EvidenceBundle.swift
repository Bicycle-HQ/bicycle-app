import Foundation

/// The evidence a brief is composed from, for one anchor. An empty `why` is correct and common.
public struct EvidenceBundle: Sendable, Equatable {
    public enum Anchor: Sendable, Equatable {
        case session(String)        // sessionID
        case ticket(String)         // url or key
        case pullRequest(String)    // url

        /// Something to learn with no change behind it; may have no footprint in the repo, so only `what` may be filled.
        case topic(String)

        /// A whole island asked about (a follow-up chip), so every question about one island shares one anchor.
        case document(islandID: String)

        /// The block a `why:<id>` click named.
        case block(islandID: String, blockID: String)
    }
    public let anchor: Anchor
    public let what: [String]
    public let how: String?
    public let why: [Deliberation]
    public let verified: [String]
    public let notVerified: [String]

    public init(anchor: Anchor, what: [String], how: String?, why: [Deliberation],
                verified: [String], notVerified: [String]) {
        self.anchor = anchor
        self.what = what
        self.how = how
        self.why = why
        self.verified = verified
        self.notVerified = notVerified
    }
}

/// One weighed decision from a turn: chosen, rejected, and the forcing constraint.
public struct Deliberation: Sendable, Equatable {
    public let decision: String
    public let rejected: [String]
    public let constraint: String?

    public init(decision: String, rejected: [String], constraint: String?) {
        self.decision = decision
        self.rejected = rejected
        self.constraint = constraint
    }
}

/// One conformer per anchor kind.
public protocol EvidenceReading: Sendable {
    func gather(for anchor: EvidenceBundle.Anchor) async throws -> EvidenceBundle
}
