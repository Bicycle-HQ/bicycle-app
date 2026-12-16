import Base
import Foundation

/// A session's durable fact store: stable `metadata` first, then volatile `summaries`, so prompts
/// reuse a cached prefix. Encode with `.sortedKeys`; arrays keep stored order so bytes stay stable.
public struct FactStoreDocument: Codable, Sendable, Equatable {
    /// Rewritten only by `MetadataOpApplier` or by seeding/upgrading from `MetadataCache`.
    public var metadata: MetadataBlock
    /// Newest first: `appendSummary` prepends, eviction drops from the end.
    public var summaries: [Summary]
    /// Per-session: two sessions in one repo never share a file, though they may share a `MetadataCache` entry.
    public let sessionID: String
    /// Provenance and `MetadataCache` look-ups only; not rendered.
    public let repoPath: String
    /// `.pending` renders an explicit line rather than an indistinguishable empty block.
    public var metadataOrigin: MetadataOrigin
    /// Ops proposed while `metadataOrigin` was `.pending`, persisted so they survive a quit. Only
    /// `deferOps` appends and only `drainDeferredOps` removes; oldest first.
    public var pendingMetadataOps: [DeferredMetadataOp]

    enum CodingKeys: String, CodingKey {
        case v
        case metadata
        case summaries
        case sessionID
        case repoPath
        case metadataOrigin
        case pendingMetadataOps
    }

    /// `Int?` so a document with no version key fails like an unknown version instead of a deeper missing-key error.
    private struct VersionProbe: Decodable {
        let v: Int?
    }

    /// Not a stored `let v: Int = 1`: synthesized `Decodable` skips a `let` with an initial value, defeating the gate.
    private static let currentVersion = 1

    public init(
        sessionID: String,
        repoPath: String,
        metadata: MetadataBlock = MetadataBlock(),
        summaries: [Summary] = [],
        metadataOrigin: MetadataOrigin = .pending,
        pendingMetadataOps: [DeferredMetadataOp] = []
    ) {
        self.sessionID = sessionID
        self.repoPath = repoPath
        self.metadata = metadata
        self.summaries = summaries
        self.metadataOrigin = metadataOrigin
        self.pendingMetadataOps = pendingMetadataOps
    }

    public init(from decoder: Decoder) throws {
        let probe = try VersionProbe(from: decoder)
        guard let v = probe.v, v == Self.currentVersion else {
            let found = probe.v.map(String.init) ?? "<missing>"
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription:
                        "FactStoreDocument: unsupported version \(found) (expected \(Self.currentVersion))"
                )
            )
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        metadata = try container.decode(MetadataBlock.self, forKey: .metadata)
        summaries = try container.decode([Summary].self, forKey: .summaries)
        sessionID = try container.decode(String.self, forKey: .sessionID)
        repoPath = try container.decode(String.self, forKey: .repoPath)
        metadataOrigin = try container.decode(MetadataOrigin.self, forKey: .metadataOrigin)
        // Documents written before this field decode with no queued ops.
        pendingMetadataOps = try container.decodeIfPresent(
            [DeferredMetadataOp].self, forKey: .pendingMetadataOps
        ) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .v)
        try container.encode(metadata, forKey: .metadata)
        try container.encode(summaries, forKey: .summaries)
        try container.encode(sessionID, forKey: .sessionID)
        try container.encode(repoPath, forKey: .repoPath)
        try container.encode(metadataOrigin, forKey: .metadataOrigin)
        try container.encode(pendingMetadataOps, forKey: .pendingMetadataOps)
    }
}

public struct DeferredMetadataOp: Codable, Sendable, Equatable {
    public let op: MetadataOp
    /// Diagnostics only; nothing branches on it.
    public let turnID: String
    /// ISO-8601 UTC, second precision. When queued, not when judged.
    public let deferredAt: String

    public init(op: MetadataOp, turnID: String, deferredAt: String) {
        self.op = op
        self.turnID = turnID
        self.deferredAt = deferredAt
    }
}

/// Only `FactStorePass.seedOrUpgrade` moves `.pending` to `.cache`; nothing moves it back.
public enum MetadataOrigin: String, Codable, Sendable, Equatable {
    case pending
    case cache
}

/// Order is stored order, not re-derived at render time, which keeps rendering byte-stable across reloads.
public struct MetadataBlock: Codable, Sendable, Equatable {
    public var productIntent: String
    public var architecture: [Entry]
    public var keyDecisions: [Entry]
    public var invariants: [Entry]
    public var openQuestions: [Entry]

    public init(
        productIntent: String = "",
        architecture: [Entry] = [],
        keyDecisions: [Entry] = [],
        invariants: [Entry] = [],
        openQuestions: [Entry] = []
    ) {
        self.productIntent = productIntent
        self.architecture = architecture
        self.keyDecisions = keyDecisions
        self.invariants = invariants
        self.openQuestions = openQuestions
    }
}

/// `id` is assigned once and never re-derived; regenerated ids would change every rendered prefix on reload.
public struct Entry: Codable, Sendable, Equatable {
    public let id: String
    public var text: String
    public var source: String
    public let addedAt: String
    /// Sticky, mirroring `OutcomeCard.truncated`.
    public var shortened: Bool
    /// Present only on the `keyDecisions` record a `retire` op appends, so compaction can drop the
    /// oldest retirement records.
    public var retirement: Retirement?

    /// Lets code tell a retirement record from an ordinary one; the readable account is in the entry's `text`.
    public struct Retirement: Codable, Sendable, Equatable {
        public let retiredID: String
        public let retiredField: String
        /// Capped, so the record still names what was lost after the entry is gone.
        public let retiredExcerpt: String
        public let reason: String

        public init(retiredID: String, retiredField: String, retiredExcerpt: String, reason: String) {
            self.retiredID = retiredID
            self.retiredField = retiredField
            self.retiredExcerpt = retiredExcerpt
            self.reason = reason
        }
    }

    public init(
        id: String,
        text: String,
        source: String,
        addedAt: String,
        shortened: Bool = false,
        retirement: Retirement? = nil
    ) {
        self.id = id
        self.text = text
        self.source = source
        self.addedAt = addedAt
        self.shortened = shortened
        self.retirement = retirement
    }
}

/// Timestamps are ISO-8601 UTC strings, never `Date`: a `Date` is not guaranteed byte-stable across a round trip.
public struct Summary: Codable, Sendable, Equatable {
    /// The identity `appendSummary` de-duplicates and upgrades on.
    public let turnID: String
    public let at: String
    public let kind: SummaryKind
    public var text: String
    public var shortened: Bool

    public init(turnID: String, at: String, kind: SummaryKind, text: String, shortened: Bool = false) {
        self.turnID = turnID
        self.at = at
        self.kind = kind
        self.text = text
        self.shortened = shortened
    }
}

/// A `.typed` summary is upgraded in place to `.dispatched` when that turn's digest later arrives.
public enum SummaryKind: String, Codable, Sendable, Equatable {
    case dispatched
    case typed
}

// MARK: - Caps and budgets

extension FactStoreDocument {
    /// `String.count`. `keyDecisionEntry` is the smallest on purpose: retirement records accumulate there.
    public enum Caps {
        public static let keyDecisionEntry = 400
        public static let invariantEntry = 600
        public static let openQuestionEntry = 700
        public static let architectureEntry = 800
        public static let productIntent = 1_000
        public static let summaryEntry = 4_000
    }

    /// Measured over the rendered text, not the JSON.
    public enum Budget {
        public static let metadata = 25_000
        public static let summaries = 35_000
        /// A count, not characters. Bounds a repo whose cache never lands; the oldest are dropped first and reported.
        public static let deferredMetadataOps = 50
    }
}

// MARK: - Capping

extension FactStoreDocument {
    /// Never appears on text that already fit.
    private static let truncationMarker = "… (truncated)"

    /// Total even for limits smaller than the marker.
    public static func capped(_ text: String, to limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        guard limit > 0 else { return ("", true) }
        guard limit > truncationMarker.count else {
            return (String(truncationMarker.prefix(limit)), true)
        }
        let keep = limit - truncationMarker.count
        return (String(text.prefix(keep)) + truncationMarker, true)
    }
}
