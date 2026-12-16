import Foundation
import Testing
@testable import Base
@testable import Work

/// `OutcomeCard.cappedToLimit()`'s descending shrink pass.
///
/// Two things must hold, and the second one is the reverse of what this
/// file asserted through round 4.
///
/// (1) `metadataOps`/`metadataOpIssues` must not be silently discarded by a
/// rebuild step that shrinks some unrelated field. `Digest.init`'s
/// parameters for both default to `[]`, so any rebuild call site that
/// forgets to pass them through loses them without a word.
///
/// (2) When those fields are themselves what makes a card oversized, they
/// must be preserved EXACTLY, even at the cost of leaving the encoded
/// record over `Limits.serialized`. This file used to require the opposite
/// -- that they be shrunk like prose -- which was wrong, and wrong in a way
/// tests were pinning in place. Since the pending-fact ledger was deleted,
/// the persisted card is the only durable record of a dispatched fact
/// write, so shrinking an op's `text` makes replay apply a different fact
/// than the one dispatched, and shrinking its `source` fails
/// `resolveSource`'s repo check and downgrades provenance from verified to
/// inferred. Their size is bounded instead at parse time, by
/// `DigestExtractor`, before anything is dispatched.
struct OutcomeCardTests {

    static func window() -> TurnWindow {
        TurnWindow(
            transcriptPath: "/tmp/does-not-matter.jsonl",
            startOffset: 0, endOffset: 128,
            rootUUID: "root-1", promptID: "prompt-1"
        )
    }

    static func card(state: OutcomeCard.State, repoPath: String = "/tmp/does-not-matter-repo", factsRecordedAt: Date? = nil) -> OutcomeCard {
        OutcomeCard(
            sessionID: "s1",
            repoPath: repoPath,
            sessionName: "a test session",
            briefExcerpt: "make a small change",
            window: window(),
            dispatchedAt: Date(timeIntervalSince1970: 1_000_000),
            stoppedAt: Date(timeIntervalSince1970: 1_000_020),
            state: state,
            factsRecordedAt: factsRecordedAt
        )
    }

    /// Shrinking `verification` (a field with strictly higher shrink
    /// priority than the digest-array category once `metadataOps` is
    /// short) must not lose the card's `metadataOps`/`metadataOpIssues`
    /// along the way. Before this change, `OutcomeCard.rebuilding(_:
    /// verification:)` rebuilt a `Digest` without passing `metadataOps`/
    /// `metadataOpIssues` through, so they silently defaulted to `[]`.
    @Test("shrinking an unrelated digest field preserves metadataOps and metadataOpIssues")
    func shrinkingVerificationPreservesMetadataOps() throws {
        // Every metadataOps/metadataOpIssues string here is kept at or
        // under the 24-character shrink floor, so the category-1 pass
        // (digest arrays + metadataOps + metadataOpIssues) finds nothing
        // of its own to shrink and the descending pass must fall through
        // to `verification` — isolating "does an unrelated shrink step
        // preserve these fields" from "are these fields shrunk correctly
        // when they are themselves oversized" (covered separately below).
        let longVerification = String(repeating: "v", count: 9_000)
        let op = MetadataOp(kind: .add, field: "invariants", id: nil, text: "keep this short entry", source: "README.md")
        let digest = Digest(
            summary: "short",
            changes: ["short change"],
            verification: longVerification,
            nextSteps: [],
            blockers: [],
            completionStatus: .completed,
            verificationStatus: .verifiedByEvidence,
            evidence: ["short evidence"],
            evidenceUnverified: [],
            metadataOps: [op],
            metadataOpIssues: ["short issue"]
        )
        let original = Self.card(state: .ready(digest))
        let originalSize = try JSONEncoder().encode(original).count
        #expect(originalSize > OutcomeCard.Limits.serialized, "precondition: the long verification pushes this over budget")

        let capped = original.cappedToLimit()

        guard case let .ready(cappedDigest) = capped.state else {
            Issue.record("expected a .ready state to survive the shrink pass")
            return
        }
        #expect(cappedDigest.metadataOps.count == 1, "metadataOps must survive a shrink of an unrelated field")
        #expect(cappedDigest.metadataOps.first?.text == "keep this short entry", "under the floor, so untouched")
        #expect(cappedDigest.metadataOps.first?.source == "README.md")
        #expect(cappedDigest.metadataOpIssues == ["short issue"])
        #expect(capped.truncated)

        let cappedSize = try JSONEncoder().encode(capped).count
        #expect(cappedSize <= OutcomeCard.Limits.serialized)
    }

    /// When a `metadataOps` element's own `text`/`source`, or a
    /// `metadataOpIssues` entry, is what makes the card oversized, the
    /// descending pass must leave all three completely alone -- and accept
    /// staying over budget as the price.
    ///
    /// `cappedToLimit()` is a pure function on whatever it is handed, so it
    /// is tested with strings far wider than `DigestExtractor` would now
    /// let through. Production cannot build this card; the guarantee still
    /// has to hold for it, because the failure it prevents is silent.
    @Test("an oversized metadataOps text/source and metadataOpIssues entry are preserved exactly, over budget")
    func oversizedMetadataOpsArePreservedNotShrunk() throws {
        let hugeText = String(repeating: "t", count: 5_000)
        let hugeSource = String(repeating: "s", count: 5_000)
        let hugeIssue = String(repeating: "i", count: 5_000)
        let op = MetadataOp(kind: .amend, field: "architecture", id: "arch-1", text: hugeText, source: hugeSource)
        let digest = Digest(
            summary: "short",
            changes: ["short change"],
            verification: "short verification",
            nextSteps: [],
            blockers: [],
            completionStatus: .completed,
            verificationStatus: .verifiedByEvidence,
            evidence: ["short evidence"],
            evidenceUnverified: [],
            metadataOps: [op],
            metadataOpIssues: [hugeIssue]
        )
        let original = Self.card(state: .ready(digest))
        let originalSize = try JSONEncoder().encode(original).count
        #expect(originalSize > OutcomeCard.Limits.serialized, "precondition: the huge op text pushes this over budget")

        let capped = original.cappedToLimit()

        guard case let .ready(cappedDigest) = capped.state else {
            Issue.record("expected a .ready state to survive the shrink pass")
            return
        }
        #expect(cappedDigest.metadataOps.count == 1, "the op must not be dropped")
        #expect(cappedDigest.metadataOps.first?.id == "arch-1")
        #expect(cappedDigest.metadataOps.first?.field == "architecture")
        #expect(
            cappedDigest.metadataOps.first?.text == hugeText,
            "op text is the dispatched fact -- shrinking it here makes replay apply a different one"
        )
        #expect(
            cappedDigest.metadataOps.first?.source == hugeSource,
            "op source decides verified vs. inferred provenance -- a cut path silently downgrades it"
        )
        #expect(cappedDigest.metadataOpIssues == [hugeIssue], "issues become placeholder ops, so they are fact-bearing too")

        let cappedSize = try JSONEncoder().encode(capped).count
        #expect(
            cappedSize > OutcomeCard.Limits.serialized,
            "and the card is expected to stay over budget: nothing shrinkable is left, which is the correct outcome, not a failure"
        )
    }

    /// The same guarantee through the other exit: `compactFallback`, the
    /// last resort once the descending pass has floored everything it may
    /// touch. It used to build its replacement `Digest` without passing
    /// `metadataOps`/`metadataOpIssues`, so they defaulted to `[]` -- the
    /// capping pass quietly discarded a fact write that had already been
    /// dispatched, in the only record left of it.
    @Test("metadataOps survive the compact fallback rather than defaulting away")
    func metadataOpsSurviveTheCompactFallback() throws {
        // Every string sits AT the 24-character shrink floor, so nothing is
        // halvable and the pass falls straight through to the fallback --
        // an implausible NUMBER of elements, not implausibly long ones.
        let flooredElement = String(repeating: "c", count: 24)
        let op = MetadataOp(kind: .add, field: "invariants", id: "inv-9", text: "a short kept entry", source: "README.md")
        let digest = Digest(
            summary: flooredElement,
            changes: Array(repeating: flooredElement, count: 500),
            verification: flooredElement,
            nextSteps: [],
            blockers: [],
            completionStatus: .completed,
            verificationStatus: .verifiedByEvidence,
            evidence: [],
            evidenceUnverified: [],
            metadataOps: [op],
            metadataOpIssues: ["a short recorded issue"]
        )
        let original = Self.card(state: .ready(digest))
        #expect(
            try JSONEncoder().encode(original).count > OutcomeCard.Limits.serialized,
            "precondition: this record is over budget"
        )

        let capped = original.cappedToLimit()

        guard case let .ready(cappedDigest) = capped.state else {
            Issue.record("expected a .ready state to survive the fallback")
            return
        }
        #expect(cappedDigest.summary == OutcomeCard.fallbackText, "precondition: the fallback path was actually taken")
        #expect(cappedDigest.metadataOps.count == 1, "the fallback gives up on prose, never on the fact write")
        #expect(cappedDigest.metadataOps.first?.id == "inv-9")
        #expect(cappedDigest.metadataOps.first?.text == "a short kept entry")
        #expect(cappedDigest.metadataOps.first?.source == "README.md")
        #expect(cappedDigest.metadataOpIssues == ["a short recorded issue"])
    }

    // MARK: - repoPath / factsRecordedAt survive both shrink paths

    /// `repoPath` and `factsRecordedAt` are not part of the truncation
    /// scheme at all (see `OutcomeCard.repoPath`'s own doc comment on why),
    /// but they ARE stored properties every `rebuilding` call site must now
    /// pass through explicitly -- exactly the class of bug this file's own
    /// docstring already warns about for `metadataOps`
    /// (`shrinkingVerificationPreservesMetadataOps`, above): a rebuild call
    /// site that forgets a field silently drops it. This is that same
    /// check for the two fields this VOI-31 durability rework added.
    @Test("repoPath and factsRecordedAt survive the descending shrink pass unchanged")
    func repoPathAndFactsRecordedAtSurviveTheDescendingShrinkPass() throws {
        let longVerification = String(repeating: "v", count: 9_000)
        let digest = Digest(
            summary: "short",
            changes: ["short change"],
            verification: longVerification,
            nextSteps: [],
            blockers: [],
            completionStatus: .completed,
            verificationStatus: .verifiedByEvidence,
            evidence: ["short evidence"],
            evidenceUnverified: []
        )
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_123)
        let original = Self.card(state: .ready(digest), repoPath: "/repo/does-not-matter", factsRecordedAt: recordedAt)
        let originalSize = try JSONEncoder().encode(original).count
        #expect(originalSize > OutcomeCard.Limits.serialized, "precondition: the long verification pushes this over budget")

        let capped = original.cappedToLimit()

        #expect(capped.repoPath == "/repo/does-not-matter", "repoPath must survive a shrink of an unrelated field, unshortened")
        #expect(capped.factsRecordedAt == recordedAt, "factsRecordedAt must survive a shrink of an unrelated field")
    }

    /// The same two fields, through the OTHER path: `compactFallback`, which
    /// only runs once the descending pass alone still leaves the record
    /// over budget. `id`/`sessionID`/`window`/timestamps are documented as
    /// preserved there; `repoPath`/`factsRecordedAt` must be too, since a
    /// fallback card is still the card `reconstructUnrecordedFacts` would
    /// need to recover from at the next launch.
    @Test("repoPath and factsRecordedAt survive the compact fallback pass unchanged")
    func repoPathAndFactsRecordedAtSurviveTheCompactFallbackPass() throws {
        // Every individual string here sits AT the 24-character shrink
        // floor (not above it), so `shrinkStep` finds nothing anywhere it
        // is allowed to halve and falls straight to `compactFallback` on
        // the first check -- an implausible number of elements (not
        // implausibly long ones) is what pushes this over budget, mirroring
        // this file's own doc comment on when that path is reached.
        let flooredElement = String(repeating: "c", count: 24)
        let digest = Digest(
            summary: flooredElement,
            changes: Array(repeating: flooredElement, count: 500),
            verification: flooredElement,
            nextSteps: [],
            blockers: [],
            completionStatus: .completed,
            verificationStatus: .verifiedByEvidence,
            evidence: [],
            evidenceUnverified: []
        )
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_456)
        let original = Self.card(state: .ready(digest), repoPath: "/repo/fallback-case", factsRecordedAt: recordedAt)
        let originalSize = try JSONEncoder().encode(original).count
        #expect(originalSize > OutcomeCard.Limits.serialized, "precondition: this record is over budget")

        let capped = original.cappedToLimit()
        let cappedSize = try JSONEncoder().encode(capped).count
        #expect(cappedSize <= OutcomeCard.Limits.serialized, "precondition: the fallback path was actually reached")

        #expect(capped.repoPath == "/repo/fallback-case", "repoPath must survive the compact fallback unshortened")
        #expect(capped.factsRecordedAt == recordedAt, "factsRecordedAt must survive the compact fallback")
    }

    // MARK: - Reading cards written by an earlier build

    /// A card file written before `repoPath` existed must still decode.
    ///
    /// This was raised in adversarial review and declined, on the reasoning
    /// that its precondition — files written by an older build — was an
    /// empty set because the app has no users. That was wrong. The app has
    /// been run throughout development, and cards from before `repoPath` are
    /// sitting on disk right now; the app shows "Could not read stored cards
    /// for session ...: The data couldn't be read because it is missing."
    ///
    /// `repoPath` is a non-optional `String`, so synthesised `Codable`
    /// requires the key. Optionals added at the same time (`factsRecordedAt`,
    /// `factsAbandonedAt`) decode fine, because synthesised decoding treats a
    /// missing key for an optional as nil — which is exactly why this went
    /// unnoticed: only ONE of the three new fields breaks.
    @Test("a card written before repoPath existed still decodes")
    func cardsFromBeforeRepoPathStillDecode() throws {
        // The shape actually on disk: no repoPath, no facts fields.
        let legacy = Data("""
        [{
          "id": "3F2504E0-4F89-11D3-9A0C-0305E82C3301",
          "sessionID": "c9b20dc1-b3e6-40a7-8d1b-a3b15cc1736a",
          "sessionName": "this is a test session",
          "briefExcerpt": "make a small change",
          "window": {
            "transcriptPath": "/tmp/t.jsonl", "startOffset": 0, "endOffset": 128,
            "rootUUID": "root-1", "promptID": "prompt-1"
          },
          "dispatchedAt": 771000000,
          "stoppedAt": 771000020,
          "resolvedAt": 771000040,
          "truncated": false,
          "state": {"extracting": {}}
        }]
        """.utf8)

        let decoder = JSONDecoder()
        let cards = try decoder.decode([OutcomeCard].self, from: legacy)

        #expect(cards.count == 1, "the file must decode rather than throwing")
        let card = try #require(cards.first)
        #expect(card.sessionID == "c9b20dc1-b3e6-40a7-8d1b-a3b15cc1736a")
        #expect(card.repoPath.isEmpty, "an absent repoPath reads as empty, not as a failure")
        #expect(card.factsRecordedAt == nil)
        #expect(card.factsAbandonedAt == nil)
        #expect(card.boardID == nil, "a card from before boardID existed has no board, and decodes")
    }

    // MARK: - boardID (VOI-147)

    /// The launch replay has only the persisted card, so the board a
    /// dispatch came from has to survive encoding, or a replayed job reaches
    /// the writer with no board.
    @Test("boardID round-trips through encoding, and survives both shrink paths")
    func boardIDRoundTrips() throws {
        let board = UUID()
        var original = Self.card(state: .extracting)
        original = OutcomeCard(
            id: original.id, sessionID: original.sessionID, repoPath: original.repoPath,
            sessionName: original.sessionName, briefExcerpt: original.briefExcerpt,
            window: original.window, dispatchedAt: original.dispatchedAt,
            stoppedAt: original.stoppedAt, state: .extracting, boardID: board
        )
        let decoded = try JSONDecoder().decode(OutcomeCard.self, from: JSONEncoder().encode(original))
        #expect(decoded.boardID == board)
        #expect(decoded == original)

        let longVerification = String(repeating: "v", count: 9_000)
        let digest = Digest(
            summary: "short", changes: [], verification: longVerification, nextSteps: [], blockers: [],
            completionStatus: .completed, verificationStatus: .verifiedByEvidence,
            evidence: [], evidenceUnverified: []
        )
        var big = original
        big.state = .ready(digest)
        #expect(big.cappedToLimit().boardID == board, "the descending shrink pass must carry boardID")

        let floored = String(repeating: "c", count: 24)
        big.state = .ready(Digest(
            summary: floored, changes: Array(repeating: floored, count: 500), verification: floored,
            nextSteps: [], blockers: [], completionStatus: .completed,
            verificationStatus: .verifiedByEvidence, evidence: [], evidenceUnverified: []
        ))
        #expect(big.cappedToLimit().boardID == board, "the compact fallback must carry boardID")
    }
}

/// `OutcomeCard.headerLine(for:)` — what the card says above the digest, and
/// in which register.
///
/// Fourth hand-run (2026-08-31): a typed "Hi" to a headless board produced a
/// card headed "Reported unknown, not verified." in orange. Both halves are
/// true and both are wrong for the occasion — those statuses were built for
/// work, and there was no work. A greeting that reads as a warning teaches
/// the person to stop reading the warnings.
///
/// The decision is here, not in the view: `CanvasMac` is an executable target
/// with no tests of its own, and "which register does this card speak in" is
/// exactly the part worth pinning.
@Suite("The card's header line")
struct OutcomeCardHeaderLineTests {

    private static func digest(
        _ completion: CompletionStatus,
        _ verification: VerificationStatus,
        changes: [String] = ["Upload.swift: retry with backoff"]
    ) -> Digest {
        Digest(
            summary: "did the thing",
            changes: changes,
            verification: "ran the tests",
            nextSteps: ["Nothing pending."],
            blockers: ["None."],
            completionStatus: completion,
            verificationStatus: verification,
            evidence: ["Tests/UploadTests.swift:41"]
        )
    }

    @Test("a verified, completed turn says nothing at all — the checkmark already did")
    func cleanSuccessIsSilent() {
        #expect(OutcomeCard.headerLine(for: Self.digest(.completed, .verifiedByEvidence)) == .none)
    }

    @Test("a turn that was asked for nothing reads plainly, not as a warning")
    func nothingAsked() {
        let greeting = Self.digest(.unknown, .notVerified, changes: ["No files were changed."])
        #expect(OutcomeCard.headerLine(for: greeting) == .note("Nothing was asked — no work to verify."))
    }

    @Test("an unknown status that DID change something is still a warning")
    func unknownWithRealChanges() {
        let worked = Self.digest(.unknown, .notVerified, changes: ["Upload.swift: retry with backoff"])
        #expect(OutcomeCard.headerLine(for: worked) == .warning("Reported unknown, not verified."))
    }

    @Test("a real partial or failed turn keeps the warning register")
    func partialAndFailedStayWarnings() {
        #expect(OutcomeCard.headerLine(for: Self.digest(.partial, .notVerified))
                == .warning("Reported partial, not verified."))
        #expect(OutcomeCard.headerLine(for: Self.digest(.failed, .verifiedByEvidence))
                == .warning("Reported failed — verified against the transcript."))
        // Even with nothing changed: "failed" is a claim about work that was
        // attempted, which is not the same as no work being asked for.
        #expect(OutcomeCard.headerLine(for: Self.digest(.failed, .notVerified, changes: ["Nothing was changed."]))
                == .warning("Reported failed, not verified."))
    }

    @Test("completed but unverified keeps the phrasing that names the false affirmative")
    func completedWithoutEvidence() {
        #expect(OutcomeCard.headerLine(for: Self.digest(.completed, .claimedWithoutEvidence))
                == .warning("Reported complete, but the transcript shows no evidence it was verified."))
    }
}
