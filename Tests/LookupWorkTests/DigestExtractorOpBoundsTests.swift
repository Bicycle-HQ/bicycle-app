import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Work

/// Where a metadata op's size is allowed to be cut.
///
/// `OutcomeCard.cappedToLimit()` will not shrink an op, because the
/// persisted card is the only durable record of a dispatched fact write and
/// shrinking one there changes the write instead of shortening how it
/// reads. That refusal is only safe if ops are bounded somewhere, and this
/// is that somewhere: parse time, before anything is dispatched, where a
/// cut is still an honest modelling decision.
struct DigestExtractorOpBoundsTests {

    static func payload(ops: [[String: Any]]) -> [String: Any] {
        [
            "summary": "did the thing",
            "changes": ["touched one file"],
            "verification": "ran the suite",
            "next_steps": ["nothing outstanding"],
            "blockers": ["none"],
            "completion_status": "completed",
            "verification_status": "verified_by_evidence",
            "evidence": ["all tests passed"],
            "metadata_ops": ops
        ]
    }

    static func digest(from payload: [String: Any]) throws -> Digest {
        switch DigestExtractor.parseDigest(from: payload) {
        case let .success(digest): return digest
        case let .failure(failure):
            Issue.record("expected the payload to parse; got \(failure)")
            throw CancellationError()
        }
    }

    /// Op text is cut to the widest metadata cap the applier uses. Every
    /// field's cap is at or below it, so this can only remove characters
    /// `MetadataOpApplier` was going to remove anyway — which is the point:
    /// the persisted op becomes byte-identical to the applied one, so a
    /// replay after a crash applies the same fact rather than a longer one
    /// that then gets cut differently.
    @Test("an over-wide op text is bounded at parse time, not left for the card to shrink")
    func opTextIsBoundedAtParseTime() throws {
        let huge = String(repeating: "t", count: 20_000)
        let digest = try Self.digest(from: Self.payload(ops: [
            ["kind": "add", "field": "invariants", "text": huge, "source": "README.md"]
        ]))

        #expect(digest.metadataOps.count == 1, "the op must be kept, just bounded")
        let text = try #require(digest.metadataOps.first?.text)
        #expect(text.count <= FactStoreDocument.Caps.productIntent, "text must be cut to the widest metadata cap")
        #expect(text.count < huge.count, "precondition: it was actually over the cap")
    }

    /// `source` is a path `resolveSource` checks against the repo to decide
    /// verified vs. inferred provenance. A cut path fails that check, so
    /// cutting one late — on the way to disk, in the record replay reads —
    /// would silently downgrade an entry's provenance. Bounded here instead,
    /// once, before dispatch.
    @Test("an over-wide op source is bounded at parse time")
    func opSourceIsBoundedAtParseTime() throws {
        let huge = String(repeating: "s", count: 20_000)
        let digest = try Self.digest(from: Self.payload(ops: [
            ["kind": "add", "field": "invariants", "text": "short", "source": huge]
        ]))

        let source = try #require(digest.metadataOps.first?.source)
        #expect(source.count <= OutcomeCard.Limits.metadataOpSource)
        #expect(source.count < huge.count, "precondition: it was actually over the bound")
    }

    /// Count, not just width. Without a count bound, a model returning
    /// hundreds of ops produces a card no capping pass is allowed to shrink.
    /// The drop is reported through `metadataOpIssues` rather than being
    /// silent — the whole failure mode being fixed here is fact writes
    /// disappearing without a trace.
    @Test("ops past the count bound are dropped with a recorded issue, not silently")
    func opCountIsBoundedAndReported() throws {
        let ops = (0..<(OutcomeCard.Limits.metadataOps + 5)).map { index in
            ["kind": "add", "field": "invariants", "text": "entry \(index)", "source": "README.md"] as [String: Any]
        }
        let digest = try Self.digest(from: Self.payload(ops: ops))

        #expect(digest.metadataOps.count == OutcomeCard.Limits.metadataOps, "the bound must hold")
        #expect(
            digest.metadataOpIssues.contains { $0.contains("metadata ops in one turn") },
            "a dropped op must be visible in metadataOpIssues, never dropped in silence"
        )
    }

    /// `field` and `id` were the two op strings left unbounded after ops
    /// stopped being shrinkable — so one model response naming a
    /// 20,000-character field produced a card that could never be cut back
    /// down, and got rewritten on every subsequent save.
    ///
    /// An op naming a field that does not exist is refused outright rather
    /// than bounded: `MetadataOpApplier` would reject it anyway, so
    /// retaining it losslessly forever buys nothing at all.
    @Test("an op naming an unknown field is refused at parse time, with the reason recorded")
    func unknownFieldIsRefusedAtParseTime() throws {
        let huge = String(repeating: "f", count: 20_000)
        let digest = try Self.digest(from: Self.payload(ops: [
            ["kind": "add", "field": huge, "text": "short", "source": "README.md"],
            ["kind": "add", "field": "invariants", "text": "kept", "source": "README.md"]
        ]))

        #expect(digest.metadataOps.count == 1, "only the op naming a real field survives")
        #expect(digest.metadataOps.first?.field == "invariants")
        #expect(
            digest.metadataOpIssues.contains { $0.contains("unknown field") },
            "the refusal must be recorded, not silent"
        )
        let encoded = try JSONEncoder().encode(digest)
        #expect(encoded.count < huge.count, "the oversized field must not have ridden along into the record")
    }

    /// The same for `id`. A generated id is `prefix-16hex`; a model-supplied
    /// one only ever names an entry that already exists, so anything past
    /// the bound cannot match one and is pure weight in a record nothing is
    /// allowed to shrink.
    @Test("an over-long op id is refused at parse time, with the reason recorded")
    func overLongOpIDIsRefusedAtParseTime() throws {
        let huge = String(repeating: "9", count: 20_000)
        let digest = try Self.digest(from: Self.payload(ops: [
            ["kind": "amend", "field": "invariants", "id": huge, "text": "short", "source": "README.md"]
        ]))

        #expect(digest.metadataOps.isEmpty, "an op whose id cannot name any entry must not be retained")
        #expect(digest.metadataOpIssues.contains { $0.contains("id longer than") })
    }
}
