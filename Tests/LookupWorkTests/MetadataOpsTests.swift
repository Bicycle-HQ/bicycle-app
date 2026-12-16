import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase

/// `MetadataOps.swift` shipped with zero tests. These cover the two
/// load-bearing guarantees `MetadataOpApplier.apply` rests on:
///
/// - a `retire` must do BOTH things -- remove the entry AND leave
///   structured, sourced provenance behind explaining why -- never one
///   without the other;
/// - the metadata budget (`FactStoreDocument.Budget.metadata`) is a hard
///   wall: an over-budget op is either refused outright or compacted into
///   fitting, but never silently truncated and never left half-applied
///   (an entry gone with nothing recorded about why is the one forbidden
///   outcome);
///
/// plus, added for the deterministic-id rework that replaces
/// `PendingFactLedger`: `apply` must be safe to call TWICE with the
/// identical `(ops, turnID)` -- the exact shape `OutcomeCoordinator.
/// reconstructUnrecordedFacts` relies on -- producing the identical id both
/// times and never a duplicate entry, while two DIFFERENT turns proposing
/// the same op at the same position must still land distinct ids.
struct MetadataOpsTests {

    // MARK: - Shared fixtures

    private static let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
    private static let fixedRepoRoot = URL(fileURLWithPath: "/tmp/metadata-ops-tests-nonexistent-repo-\(UUID().uuidString)")
    private static let fixedAddedAt = "2024-01-01T00:00:00Z"

    /// Renders `block` exactly the way `MetadataOpApplier` measures it
    /// against budget: wrapped in a throwaway `.cache`-origin document,
    /// through `FactStoreRenderer.metadata(_:)`, measured with
    /// `String.count` -- never on JSON bytes, never estimated.
    private static func measure(_ block: MetadataBlock) -> Int {
        let doc = FactStoreDocument(sessionID: "measure", repoPath: "", metadata: block, metadataOrigin: .cache)
        return FactStoreRenderer.metadata(doc).count
    }

    /// Applies `ops` to an empty block for `turnID` and returns the ids the
    /// applier generated, in order.
    private static func generatedIDs(for ops: [MetadataOp], turnID: String) -> [String] {
        let (result, _) = MetadataOpApplier.apply(
            ops, turnID: turnID, to: MetadataBlock(), repoRoot: fixedRepoRoot, commonDir: nil, now: fixedNow
        )
        return result.invariants.map(\.id)
    }

    private static func tempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("metadataops-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// Fills `block.architecture` with fixed-size filler entries until the
    /// rendered metadata is "just under" `Budget.metadata` -- specifically,
    /// until adding one more filler entry would land within `gapFloor`
    /// characters of the budget. This leaves a known, bounded, small gap
    /// (never exact, but tightly bounded) that a caller can reason about:
    /// small enough that a modestly sized op is guaranteed to breach it.
    private static func fillJustUnderBudget(_ block: MetadataBlock, gapFloor: Int) -> MetadataBlock {
        var current = block
        var counter = 0
        while true {
            let entry = Entry(
                id: "arch-fill-\(counter)", text: String(repeating: "f", count: 20),
                source: "inferred", addedAt: fixedAddedAt, shortened: false
            )
            var trial = current
            trial.architecture.append(entry)
            if Self.measure(trial) > FactStoreDocument.Budget.metadata - gapFloor {
                return current
            }
            current = trial
            counter += 1
        }
    }

    // MARK: - AC9: retire deletes AND records why, with structured provenance

    @Test("retire removes the entry and records why in keyDecisions with structured provenance")
    func retireRemovesTheEntryAndRecordsWhyInKeyDecisionsWithStructuredProvenance() {
        let sentinel = "SENTINEL-INVARIANT-2d90"
        var block = MetadataBlock(productIntent: "a test project")
        block.invariants = [
            Entry(id: "inv-3", text: sentinel, source: "some-source", addedAt: Self.fixedAddedAt, shortened: false)
        ]
        let originalKeyDecisionsCount = block.keyDecisions.count

        let op = MetadataOp(
            kind: .retire, field: "invariants", id: "inv-3",
            text: "superseded by the flock discipline", source: "some-source"
        )

        let (result, outcomes) = MetadataOpApplier.apply(
            [op], turnID: "turn-retire-provenance", to: block, repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )

        #expect(outcomes.count == 1)
        guard case .applied = outcomes[0] else {
            Issue.record("expected the retire to apply; got \(outcomes[0])")
            return
        }

        #expect(!result.invariants.contains { $0.id == "inv-3" }, "the retired entry must be gone from invariants")
        #expect(
            result.keyDecisions.count == originalKeyDecisionsCount + 1,
            "exactly one keyDecisions record must be appended -- an implementation that merely deletes fails this"
        )

        guard let record = result.keyDecisions.last else {
            Issue.record("no keyDecisions record was appended")
            return
        }
        #expect(record.text.contains("inv-3"), "the record must name what was retired")
        #expect(record.text.contains("superseded by the flock discipline"), "the record must carry the reason")
        #expect(!record.source.isEmpty, "the record must be sourced")

        guard let retirement = record.retirement else {
            Issue.record("the appended record carries no structured retirement provenance -- an unmarked record fails provenance")
            return
        }
        #expect(retirement.retiredID == "inv-3")
        #expect(retirement.retiredField == "invariants")

        // The sentinel must survive ONLY inside the retirement record: not
        // as a live invariant (it was removed), and not duplicated anywhere
        // else in the rendered metadata.
        let doc = FactStoreDocument(sessionID: "s", repoPath: "/repo", metadata: result, metadataOrigin: .cache)
        let rendered = FactStoreRenderer.metadata(doc)
        let occurrences = rendered.components(separatedBy: sentinel).count - 1
        #expect(occurrences == 1, "the sentinel must appear exactly once in the rendered metadata, found \(occurrences) times")

        guard let keyDecisionsRange = rendered.range(of: "## Key decisions"),
              let invariantsRange = rendered.range(of: "## Invariants"),
              let sentinelRange = rendered.range(of: sentinel) else {
            Issue.record("could not locate expected section headers or sentinel in rendered metadata")
            return
        }
        #expect(
            sentinelRange.lowerBound >= keyDecisionsRange.upperBound && sentinelRange.upperBound <= invariantsRange.lowerBound,
            "the sentinel must sit inside the Key decisions section specifically, not elsewhere"
        )
    }

    // MARK: - AC12: budget is a hard wall -- refused or compacted, never half-applied

    @Test("an over-budget add is refused and an unretirable retire is refused rather than partially applied")
    func anOverBudgetAddIsRefusedAndAnUnretirableRetireIsRefusedRatherThanPartiallyApplied() throws {
        try caseAOverBudgetAddIsRefusedByteIdenticalOnReload()
        caseBOverBudgetRetireCompactsNamingExactlyWhatWasDropped()
        caseCUnretirableRetireIsRejectedWithTheEntryStillPresent()
    }

    /// (a) Fill metadata to just under budget, apply an `add` that would
    /// breach it, assert `.rejected(op:reason: .wouldExceedBudget)`, then
    /// reload through a FRESH `FactStore` and assert the metadata bytes
    /// equal the pre-op bytes exactly. `add` never compacts -- an
    /// implementation that silently truncated the new entry to make it fit
    /// would fail both the rejection assertion and the byte-equality one.
    private func caseAOverBudgetAddIsRefusedByteIdenticalOnReload() throws {
        var block = MetadataBlock(productIntent: "case a project")
        block = Self.fillJustUnderBudget(block, gapFloor: 60)

        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FactStore(directory: dir)
        let sessionID = "case-a"
        let doc = FactStoreDocument(sessionID: sessionID, repoPath: "/repo", metadata: block, metadataOrigin: .cache)
        try store.save(doc)
        let preOpBytes = Data(FactStoreRenderer.metadata(doc).utf8)

        let addOp = MetadataOp(
            kind: .add, field: "architecture", text: String(repeating: "y", count: 500), source: "some-source"
        )
        let (result, outcomes) = MetadataOpApplier.apply(
            [addOp], turnID: "turn-case-a", to: block, repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )

        #expect(outcomes.count == 1)
        guard case .rejected(_, let reason) = outcomes[0], reason == .wouldExceedBudget else {
            Issue.record("expected the over-budget add to be rejected .wouldExceedBudget; got \(outcomes[0])")
            return
        }
        #expect(result == block, "a rejected op must leave the block exactly as it was, never partially applied")

        let freshStore = FactStore(directory: dir)
        let reloaded = try freshStore.load(sessionID: sessionID)
        let reloadedBytes = Data(FactStoreRenderer.metadata(reloaded).utf8)
        #expect(reloadedBytes == preOpBytes, "the reloaded metadata bytes must equal the pre-op bytes exactly")
    }

    /// (b) Fill to just under budget WITH three prior retirement records
    /// present (plus one ordinary, non-retirement keyDecisions entry
    /// deliberately placed OLDEST of all four), apply a `retire` that would
    /// breach budget, and assert `.applied(op:compacted:)` naming exactly
    /// the dropped retirement record ids, that no non-retirement key
    /// decision was ever dropped, and that the result fits the budget.
    ///
    /// The sizes here are deliberately generous: each retirement record
    /// (~415 rendered characters) vastly exceeds the deficit the retire op
    /// itself can create against a "just under budget" fill (at most ~136
    /// characters, by construction below), so dropping exactly the single
    /// oldest retirement record is guaranteed sufficient every time.
    private func caseBOverBudgetRetireCompactsNamingExactlyWhatWasDropped() {
        var block = MetadataBlock(productIntent: "case b project")
        block.invariants = [
            Entry(id: "inv-target-b", text: "T", source: "inferred", addedAt: Self.fixedAddedAt, shortened: false)
        ]
        let ordinary = Entry(
            id: "dec-ordinary-b", text: "an ordinary key decision, not a retirement",
            source: "inferred", addedAt: Self.fixedAddedAt, shortened: false
        )
        func retirementEntry(_ id: String) -> Entry {
            Entry(
                id: id, text: String(repeating: "r", count: 380), source: "inferred",
                addedAt: Self.fixedAddedAt, shortened: false,
                retirement: Entry.Retirement(
                    retiredID: "already-gone-\(id)", retiredField: "invariants",
                    retiredExcerpt: "x", reason: "a prior retirement"
                )
            )
        }
        // `ordinary` sits OLDEST (first) on purpose: if compaction ever
        // dropped by raw position rather than filtering on
        // `retirement != nil`, it would drop this one first -- and it must
        // never be dropped, regardless of position.
        block.keyDecisions = [
            ordinary, retirementEntry("ret-old-1"), retirementEntry("ret-old-2"), retirementEntry("ret-old-3")
        ]

        block = Self.fillJustUnderBudget(block, gapFloor: 60)

        let op = MetadataOp(
            kind: .retire, field: "invariants", id: "inv-target-b",
            text: String(repeating: "r", count: 150), source: "some-source"
        )
        let (result, outcomes) = MetadataOpApplier.apply(
            [op], turnID: "turn-case-b", to: block, repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )

        #expect(outcomes.count == 1)
        guard case .applied(_, let compacted) = outcomes[0] else {
            Issue.record("expected the retire to apply via compaction; got \(outcomes[0])")
            return
        }
        #expect(!compacted.isEmpty, "this scenario was constructed to require compaction")
        #expect(compacted == ["ret-old-1"], "the single oldest retirement record must be dropped, and nothing else")
        #expect(!result.keyDecisions.contains { $0.id == "ret-old-1" })
        #expect(result.keyDecisions.contains { $0.id == "ret-old-2" })
        #expect(result.keyDecisions.contains { $0.id == "ret-old-3" })
        #expect(
            result.keyDecisions.contains { $0.id == "dec-ordinary-b" },
            "a non-retirement key decision must never be dropped"
        )
        #expect(Self.measure(result) <= FactStoreDocument.Budget.metadata, "the compacted result must fit the budget")
    }

    /// (c) The case v1 left undefined: fill to just under budget with NO
    /// retirement records anywhere, then retire a tiny entry whose
    /// retirement record (composed prose, well over a hundred characters)
    /// is far larger than the one-line entry it removes. Compaction has
    /// nothing whatsoever it is allowed to drop, so the whole op must be
    /// REJECTED -- and the forbidden outcome is an entry deleted while its
    /// record was never recorded, so the target entry must still be
    /// present in the (unchanged) result.
    private func caseCUnretirableRetireIsRejectedWithTheEntryStillPresent() {
        var block = MetadataBlock(productIntent: "case c project")
        block.invariants = [
            Entry(id: "inv-target-c", text: "T", source: "inferred", addedAt: Self.fixedAddedAt, shortened: false)
        ]
        // No keyDecisions at all -- and specifically no retirement records
        // -- so compaction has nothing it is allowed to drop.
        block = Self.fillJustUnderBudget(block, gapFloor: 60)

        let op = MetadataOp(
            kind: .retire, field: "invariants", id: "inv-target-c",
            text: String(repeating: "r", count: 150), source: "some-source"
        )
        let (result, outcomes) = MetadataOpApplier.apply(
            [op], turnID: "turn-case-c", to: block, repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )

        #expect(outcomes.count == 1)
        guard case .rejected(_, let reason) = outcomes[0], reason == .wouldExceedBudget else {
            Issue.record("expected the unretirable retire to be rejected .wouldExceedBudget; got \(outcomes[0])")
            return
        }
        #expect(result == block, "a rejected retire must leave the block exactly as it was")
        #expect(
            result.invariants.contains { $0.id == "inv-target-c" },
            "the target entry must still be present -- never deleted with nothing recorded about why"
        )
    }

    // MARK: - Deterministic ids: replaying an `add` for the same turn is a no-op, not a duplicate

    /// The root-cause fix this whole redesign rests on: `applyAdd` used to
    /// mint a fresh `UUID()` on every call, so replaying the identical op
    /// always produced a second entry. Applying the identical `[op]` for
    /// the identical `turnID` twice in a row must now yield the identical
    /// entry id both times, and the SECOND call must leave the block with
    /// exactly one entry -- not two -- which is what makes
    /// `OutcomeCoordinator.reconstructUnrecordedFacts` safe to call
    /// unconditionally on every launch.
    @Test("applying the same add op for the same turn twice mints the identical id and does not duplicate the entry")
    func replayingTheSameAddOpForTheSameTurnDoesNotDuplicate() {
        let block = MetadataBlock(productIntent: "idempotent add project")
        let op = MetadataOp(kind: .add, field: "invariants", text: "must stay true", source: "README.md")

        let (firstResult, firstOutcomes) = MetadataOpApplier.apply(
            [op], turnID: "turn-idempotent-add", to: block, repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )
        guard case .applied = firstOutcomes.first else {
            Issue.record("expected the first apply to succeed; got \(firstOutcomes)")
            return
        }
        #expect(firstResult.invariants.count == 1, "the first apply must create exactly one entry")
        guard let firstID = firstResult.invariants.first?.id else {
            Issue.record("no entry was created by the first apply")
            return
        }

        // A SECOND apply of the identical op, for the identical turn,
        // against the block the first apply already produced -- the exact
        // shape a reconstruction replay takes.
        let (secondResult, secondOutcomes) = MetadataOpApplier.apply(
            [op], turnID: "turn-idempotent-add", to: firstResult,
            repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )
        guard case .applied = secondOutcomes.first else {
            Issue.record("expected the replayed apply to report .applied (a no-op), not a rejection; got \(secondOutcomes)")
            return
        }
        #expect(secondResult.invariants.count == 1, "a replayed add must not create a second entry")
        #expect(secondResult.invariants.first?.id == firstID, "the replayed add must recompute the identical id")
        #expect(secondResult == firstResult, "a replayed add must leave the block byte-for-byte unchanged from the first apply")
    }

    /// The same guarantee for `retire`: the SOURCE entry is gone after the
    /// first apply, so a second apply cannot re-derive its outcome by
    /// looking the source entry up again -- it must recognise its OWN
    /// already-appended `keyDecisions` record by id instead (see
    /// `MetadataOpApplier.applyRetire`'s own doc comment). Replaying must
    /// not append a second retirement record.
    @Test("applying the same retire op for the same turn twice does not append a second retirement record")
    func replayingTheSameRetireOpForTheSameTurnDoesNotDuplicate() {
        var block = MetadataBlock(productIntent: "idempotent retire project")
        block.invariants = [
            Entry(id: "inv-1", text: "will be retired", source: "inferred", addedAt: Self.fixedAddedAt, shortened: false)
        ]
        let op = MetadataOp(kind: .retire, field: "invariants", id: "inv-1", text: "superseded", source: "README.md")

        let (firstResult, firstOutcomes) = MetadataOpApplier.apply(
            [op], turnID: "turn-idempotent-retire", to: block, repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )
        guard case .applied = firstOutcomes.first else {
            Issue.record("expected the first retire to apply; got \(firstOutcomes)")
            return
        }
        #expect(!firstResult.invariants.contains { $0.id == "inv-1" })
        #expect(firstResult.keyDecisions.count == 1, "the first retire must append exactly one retirement record")

        let (secondResult, secondOutcomes) = MetadataOpApplier.apply(
            [op], turnID: "turn-idempotent-retire", to: firstResult,
            repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )
        guard case .applied = secondOutcomes.first else {
            Issue.record("expected the replayed retire to report .applied (a no-op), not a rejection; got \(secondOutcomes)")
            return
        }
        #expect(secondResult.keyDecisions.count == 1, "a replayed retire must not append a second retirement record")
        #expect(secondResult == firstResult, "a replayed retire must leave the block byte-for-byte unchanged from the first apply")
    }

    /// Collision safety: two DIFFERENT turns each proposing an `add` at the
    /// same position (index 0) against the same field must land DISTINCT
    /// ids -- `turnID` is folded into the hash precisely so `field`/
    /// `opIndex` alone (which two unrelated turns can easily share) are
    /// never enough to collide.
    @Test("two different turns proposing the same op at the same position mint distinct ids")
    func twoDifferentTurnsProposingTheSameOpMintDistinctIDs() {
        let block = MetadataBlock(productIntent: "collision-safety project")
        let op = MetadataOp(kind: .add, field: "invariants", text: "must stay true", source: "README.md")

        let (resultA, _) = MetadataOpApplier.apply(
            [op], turnID: "turn-A", to: block, repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )
        let (resultB, _) = MetadataOpApplier.apply(
            [op], turnID: "turn-B", to: block, repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )

        guard let idA = resultA.invariants.first?.id, let idB = resultB.invariants.first?.id else {
            Issue.record("expected both turns to create an entry")
            return
        }
        #expect(idA != idB, "different turns must never mint the same entry id for the same op")
    }

    /// Collision safety, the other axis: within ONE turn, two ADD ops
    /// against the SAME field must land distinct ids from each other too --
    /// `opIndex` (their position in the ops array) is what keeps them
    /// apart, since `turnID` and `field` alone would be identical for both.
    @Test("two ops in the same turn against the same field mint distinct ids")
    func twoOpsInTheSameTurnAgainstTheSameFieldMintDistinctIDs() {
        let block = MetadataBlock(productIntent: "same-turn collision-safety project")
        let opOne = MetadataOp(kind: .add, field: "invariants", text: "first invariant", source: "README.md")
        let opTwo = MetadataOp(kind: .add, field: "invariants", text: "second invariant", source: "README.md")

        let (result, outcomes) = MetadataOpApplier.apply(
            [opOne, opTwo], turnID: "turn-two-ops", to: block,
            repoRoot: Self.fixedRepoRoot, commonDir: nil, now: Self.fixedNow
        )

        #expect(outcomes.count == 2)
        #expect(result.invariants.count == 2, "both ops must have applied")
        let ids = Set(result.invariants.map(\.id))
        #expect(ids.count == 2, "the two ops must mint distinct ids from each other")
    }

    // MARK: - Generated op identity

    /// Op ids are SHA-256 over `(turnID, field, opIndex)`, truncated. How
    /// much is kept is the whole question: the first version kept 8 hex
    /// characters -- 32 bits -- under a comment arguing from SHA-256's
    /// collision resistance, which retained bits do not inherit.
    ///
    /// It matters because a collision here is silent. `applyAdd` reads a
    /// matching id as "already applied" and drops the unrelated op without
    /// an issue, a log line, or any other trace. Entries accumulate in a
    /// field until `Budget.metadata`, so a thousand in one field is
    /// reachable, and at 32 bits that is roughly a 1-in-10,000 chance of
    /// losing one -- rare enough never to be reproduced, common enough to
    /// happen.
    ///
    /// 64 bits puts the same case near 3e-14. The test pins the width
    /// rather than trying to exhibit a collision, since exhibiting one is
    /// the thing that is computationally out of reach.
    @Test("a generated op id retains 64 bits of the digest, not 32")
    func generatedOpIDsRetainSixtyFourBits() {
        let ops = [
            MetadataOp(kind: .add, field: "invariants", id: nil, text: "first", source: "README.md"),
            MetadataOp(kind: .add, field: "invariants", id: nil, text: "second", source: "README.md")
        ]
        let ids = Self.generatedIDs(for: ops, turnID: "turn-a")

        #expect(ids.count == 2, "precondition: both ops were applied and given ids")
        for id in ids {
            let hex = id.drop(while: { $0 != "-" }).dropFirst()
            #expect(
                hex.count == 16,
                "a 16-character hex tail keeps 64 bits; 8 keeps 32, which is not collision-safe for an accumulating store"
            )
            let isHex = hex.allSatisfy { $0.isHexDigit }
            #expect(isHex, "the tail must be hex")
        }
        #expect(Set(ids).count == 2, "two ops in one turn and field must not share an id")

        // Determinism is the other half: replaying the same turn has to
        // regenerate the same ids, or replay applies everything twice.
        let replayed = Self.generatedIDs(for: ops, turnID: "turn-a")
        #expect(replayed == ids, "the same (turnID, field, opIndex) must always produce the same id")

        let otherTurn = Self.generatedIDs(for: ops, turnID: "turn-b")
        #expect(Set(otherTurn).isDisjoint(with: Set(ids)), "a different turn must produce different ids")
    }
}
