import Foundation
import Testing
@testable import Base
@testable import Work

/// CanvasStore shipped with NO tests at all, while the agent that wrote it
/// reported `testsVerifiedFailingFirst: true`. These cover the persistence
/// invariants the feature actually rests on — including the first-card case an
/// adversarial reviewer flagged twice as a fatal defect.
struct CanvasStoreTests {

    static func tempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("canvasstore-\(UUID().uuidString)", isDirectory: true)
    }

    static let successDigest = Digest(
        summary: "did the thing",
        changes: ["touched one file"],
        verification: "ran the suite",
        nextSteps: [],
        blockers: [],
        completionStatus: .completed,
        verificationStatus: .verifiedByEvidence,
        evidence: ["all tests passed"],
        evidenceUnverified: []
    )

    static func card(sessionID: String = "s1",
                     id: UUID = UUID(),
                     stoppedAt: Date = Date(timeIntervalSince1970: 1_000_000),
                     state: OutcomeCard.State = .extracting,
                     resolvedAt: Date? = nil,
                     factsRecordedAt: Date? = nil) -> OutcomeCard {
        OutcomeCard(
            id: id,
            sessionID: sessionID,
            repoPath: "/tmp/does-not-matter-repo",
            sessionName: "a test session",
            briefExcerpt: "make a small change",
            window: TurnWindow(transcriptPath: "/tmp/does-not-matter.jsonl",
                               startOffset: 0, endOffset: 128,
                               rootUUID: "root-1", promptID: "prompt-1"),
            dispatchedAt: stoppedAt.addingTimeInterval(-20),
            stoppedAt: stoppedAt,
            resolvedAt: resolvedAt,
            state: state,
            factsRecordedAt: factsRecordedAt
        )
    }

    /// The first card for a session must persist into a directory that does
    /// not yet contain that session's file.
    ///
    /// Raised twice as a HIGH defect on the reasoning that
    /// `FileManager.replaceItemAt` requires an existing original. On this
    /// platform it does not — it creates the target — and a live end-to-end run
    /// persisted a session's first card correctly. This test is the durable
    /// answer, so the claim is settled by an artifact in the repo rather than
    /// by argument.
    @Test("the first card for a session persists into an empty directory")
    func firstCardForASessionPersists() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        #expect(!FileManager.default.fileExists(atPath: store.url(for: "s1").path),
               "precondition: nothing exists for this session yet")

        let saved = try store.upsert(Self.card())
        #expect(saved.count == 1)
        #expect(FileManager.default.fileExists(atPath: store.url(for: "s1").path),
               "the first upsert must create the session's file")

        let reloaded = try store.load(sessionID: "s1")
        #expect(reloaded.count == 1)
        #expect(reloaded.first?.briefExcerpt == "make a small change")
    }

    @Test("a second card replaces the file without losing the first")
    func secondCardKeepsTheFirst() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        _ = try store.upsert(Self.card(stoppedAt: Date(timeIntervalSince1970: 1_000_000)))
        _ = try store.upsert(Self.card(stoppedAt: Date(timeIntervalSince1970: 2_000_000)))

        let reloaded = try store.load(sessionID: "s1")
        #expect(reloaded.count == 2, "the existing card was lost when the second was written")
        #expect(reloaded[0].stoppedAt > reloaded[1].stoppedAt, "newest first")
    }

    @Test("upserting the same id updates in place rather than duplicating")
    func upsertIsIdempotentOnID() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        let id = UUID()
        _ = try store.upsert(Self.card(id: id, state: .extracting))
        var updated = Self.card(id: id, state: .interrupted("stopped"))
        updated.resolvedAt = Date(timeIntervalSince1970: 3_000_000)
        _ = try store.upsert(updated)

        let reloaded = try store.load(sessionID: "s1")
        #expect(reloaded.count == 1, "the same card id was stored twice")
        #expect(reloaded.first?.state == .interrupted("stopped"))
    }

    /// A card left mid-extraction when the app quits must never come back
    /// looking like it succeeded — a stated invariant of the feature.
    @Test("an extracting card left behind by a quit is repaired to interrupted, never to success")
    func extractingCardIsRepairedOnLoad() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        _ = try store.upsert(Self.card(state: .extracting))

        let repaired = try store.loadRepairingInFlight(sessionID: "s1")
        #expect(repaired.count == 1)
        guard case .interrupted = repaired.first?.state else {
            Issue.record("an .extracting card survived a relaunch as \(String(describing: repaired.first?.state))")
            return
        }
        #expect(repaired.first?.resolvedAt != nil, "a repaired card must be resolved, not left open")

        // And the repair must be PERSISTED, not just returned to this caller.
        let reloaded = try store.load(sessionID: "s1")
        guard case .interrupted = reloaded.first?.state else {
            Issue.record("the repair was returned but never written to disk")
            return
        }
    }

    @Test("loading a session that has never been written returns empty, not an error")
    func missingSessionLoadsEmpty() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)
        #expect(try store.load(sessionID: "never-seen").isEmpty)
    }

    @Test("a session's card list is capped so a long-lived session cannot grow it without bound")
    func cardListIsCapped() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        for i in 0..<(CanvasStore.maxCards + 10) {
            _ = try store.upsert(Self.card(stoppedAt: Date(timeIntervalSince1970: 1_000_000 + Double(i))))
        }
        let reloaded = try store.load(sessionID: "s1")
        #expect(reloaded.count == CanvasStore.maxCards, "the cap did not hold")
        // The cap must drop the OLDEST, not the newest.
        #expect(reloaded.first?.stoppedAt == Date(timeIntervalSince1970: 1_000_000 + Double(CanvasStore.maxCards + 9)))
    }

    /// Two writers must not silently lose each other's cards.
    ///
    /// `upsert` is a read-modify-write of the whole per-session file. Atomic
    /// rename prevents a TORN file; it does nothing about LOST UPDATES. Nothing
    /// stops a second Canvas instance — there is no single-instance guard, and
    /// the built product is a bare executable people launch directly.
    ///
    /// Separate `CanvasStore` values with separate descriptors, which is what
    /// two processes look like to `flock`: locks are per open-file-description,
    /// so this contends exactly as a second app instance would.
    @Test("concurrent writers do not lose cards")
    func concurrentWritersDoNotLoseCards() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let writers = 12
        DispatchQueue.concurrentPerform(iterations: writers) { i in
            let store = CanvasStore(directory: dir)   // a distinct writer each time
            _ = try? store.upsert(Self.card(stoppedAt: Date(timeIntervalSince1970: 1_000_000 + Double(i))))
        }

        let reloaded = try CanvasStore(directory: dir).load(sessionID: "s1")
        #expect(reloaded.count == writers,
               "expected all \(writers) cards, found \(reloaded.count) — a concurrent write was lost")
    }

    /// A terminal result must not be reverted by a concurrent launch repair.
    ///
    /// The nastiest form of the lost update: one instance repairing an
    /// in-flight card while another finishes that extraction. The user is then
    /// shown a FAILURE for work that actually succeeded.
    @Test("a concurrent launch repair cannot revert a card that finished successfully")
    func launchRepairDoesNotRevertAFinishedCard() throws {
        // Repeated, deliberately. With a single pair of writers the race almost
        // never manifests, so one round is indistinguishable from absence — the
        // failure mode this project has been bitten by before. Thirty rounds
        // makes an unsynchronised interleaving overwhelmingly likely.
        for round in 0..<30 {
            let dir = Self.tempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let id = UUID()
            _ = try CanvasStore(directory: dir).upsert(Self.card(id: id, state: .extracting))

            DispatchQueue.concurrentPerform(iterations: 2) { i in
                let store = CanvasStore(directory: dir)
                if i == 0 {
                    _ = try? store.loadRepairingInFlight(sessionID: "s1")
                } else {
                    var done = Self.card(id: id, state: .ready(Self.successDigest))
                    done.resolvedAt = Date(timeIntervalSince1970: 2_000_000)
                    _ = try? store.upsert(done)
                }
            }

            let reloaded = try CanvasStore(directory: dir).load(sessionID: "s1")
            #expect(reloaded.count == 1, "round \(round): the card was duplicated or lost under contention")

            // The finished result must survive. A launch repair reverting a
            // `.ready` card to `.interrupted` shows the user a FAILURE for work
            // that actually succeeded — the worst outcome available here.
            guard case .ready = reloaded.first?.state else {
                Issue.record("round \(round): a finished .ready card was reverted to \(String(describing: reloaded.first?.state))")
                return
            }
        }
    }

    /// Quarantine must not leave litter the next launch keeps tripping over.
    @Test("a quarantined corrupt file is not re-ingested as a live session")
    func quarantinedFileIsNotReIngested() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        // A corrupt session file, as a truncated write would leave.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{ this is not valid json".utf8).write(to: store.url(for: "s1"))
        #expect(throws: (any Error).self) { try store.load(sessionID: "s1") }

        _ = try store.quarantine(sessionID: "s1")
        // Recovery continues: a fresh card lands for the same session.
        _ = try store.upsert(Self.card())

        let (sessions, errors) = try store.loadAll()
        #expect(errors.isEmpty,
               "a quarantined file is still being decoded on load: \(errors.map(\.localizedDescription))")
        #expect(sessions.count == 1, "loadAll reported \(sessions.count) sessions; the quarantined file leaked in as one")
        #expect(sessions["s1"]?.count == 1)
        #expect(!sessions.keys.contains { $0.contains(".corrupt-") },
               "a phantom session id was derived from a quarantine filename")
    }


    /// A live session must never be skipped because of what its id looks like.
    ///
    /// Quarantined files are excluded by WHERE they live, not by their name. A
    /// name-based guard was tried and removed: `percentEncode` preserves `.`
    /// and `-`, so an id like `team.corrupt-prod` produced a filename matching
    /// the guard, and that session's cards silently vanished from the archive
    /// while its in-flight card was never repaired.
    @Test("a session whose id resembles a quarantine filename still loads")
    func sessionIDResemblingQuarantineStillLoads() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        let awkward = "team.corrupt-prod"
        _ = try store.upsert(Self.card(sessionID: awkward))

        let (sessions, errors) = try store.loadAll()
        #expect(errors.isEmpty, "unexpected errors: \(errors)")
        #expect(sessions[awkward]?.count == 1,
               "a live session was skipped because its id resembles a quarantine filename")

        // And it must still be repairable on launch.
        let repaired = try store.loadRepairingInFlight(sessionID: awkward)
        #expect(repaired.count == 1)
    }

    // MARK: - Retention vs. durability

    /// The newest-`maxCards` trim is a DISPLAY bound, but since the
    /// pending-fact ledger was deleted a card is also the only durable
    /// record of a fact write that has not landed yet.
    ///
    /// Before this change the trim was unconditional, so a session that
    /// resolved more than `maxCards` turns while fact-store I/O was slow or
    /// wedged would have a routine display trim delete a dispatched write
    /// that nothing else recorded. `reconstructUnrecordedFacts()` can only
    /// replay what it finds on disk, so the write was simply gone.
    @Test("a card whose fact write has not landed survives the newest-maxCards trim")
    func unconfirmedCardsAreNotEvictedByTheDisplayTrim() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        // The oldest card in the session, and its fact write never landed.
        let strandedID = UUID()
        _ = try store.upsert(Self.card(
            id: strandedID,
            stoppedAt: Date(timeIntervalSince1970: 1_000_000),
            state: .ready(Self.successDigest)
        ))

        // Bury it under a full display window of newer, confirmed cards.
        for index in 1...CanvasStore.maxCards {
            _ = try store.upsert(Self.card(
                stoppedAt: Date(timeIntervalSince1970: 2_000_000 + Double(index)),
                state: .ready(Self.successDigest),
                factsRecordedAt: Date(timeIntervalSince1970: 2_500_000)
            ))
        }

        let reloaded = try store.load(sessionID: "s1")
        #expect(
            reloaded.contains { $0.id == strandedID },
            "past the display bound with a fact write that never landed: trimming it destroys the only record of a dispatched write"
        )
        #expect(
            reloaded.filter({ $0.factsRecordedAt != nil }).count == CanvasStore.maxCards,
            "confirmed cards are still bounded by maxCards -- the exemption is only for unconfirmed ones"
        )
    }

    /// Retention alone answers a fact store that is SLOW. A fact store that
    /// is permanently broken is a different question, and the exemption on
    /// its own answered it badly: every subsequent card retained forever,
    /// the whole file rewritten on every save, every card re-scheduled on
    /// every launch, and no state that ever ends.
    ///
    /// Past `maxUnconfirmedRetained` the oldest are marked
    /// `factsAbandonedAt` instead. That is the terminal disposition: the
    /// replay set stops growing, and what was given up on is nameable on
    /// the card rather than quietly trimmed out from under everyone.
    @Test("a permanently failing fact store cannot grow the retention exemption without bound")
    func theRetentionExemptionIsItselfBounded() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        let overshoot = 25
        let total = CanvasStore.maxCards + CanvasStore.maxUnconfirmedRetained + overshoot
        for index in 0..<total {
            _ = try store.upsert(Self.card(
                stoppedAt: Date(timeIntervalSince1970: 1_000_000 + Double(index)),
                state: .ready(Self.successDigest)
            ))
        }

        let reloaded = try store.load(sessionID: "s1")
        let replayable = reloaded.filter { $0.factsRecordedAt == nil && $0.factsAbandonedAt == nil }
        #expect(
            replayable.count <= CanvasStore.maxCards + CanvasStore.maxUnconfirmedRetained,
            "the set reconstruction replays must stay bounded when writes never land"
        )
        #expect(
            reloaded.contains { $0.factsAbandonedAt != nil },
            "the overflow must be marked abandoned, so the loss is nameable rather than silently trimmed"
        )
        // The oldest are the ones given up on -- a card is abandoned by age,
        // so the most recent work is the work still being retried.
        let abandonedStops = reloaded.filter { $0.factsAbandonedAt != nil }.map(\.stoppedAt)
        let liveStops = replayable.map(\.stoppedAt)
        if let newestAbandoned = abandonedStops.max(), let oldestLive = liveStops.min() {
            #expect(newestAbandoned < oldestLive, "abandonment must take the oldest first, never the newest")
        }
    }

    /// Abandonment is irreversible, so which card receives it must not be
    /// arbitrary. Ordering by `stoppedAt` alone is a strict weak ordering,
    /// not a total one: cards sharing a timestamp compare equal in both
    /// directions and Swift's sort is not documented as stable, so the tail
    /// of the order — the part that decides the victim — was undefined
    /// exactly when Stop events shared a second.
    @Test("cards sharing a stoppedAt are ordered deterministically, so abandonment has a defined victim")
    func tiedTimestampsHaveATotalOrder() throws {
        let tied = Date(timeIntervalSince1970: 1_400_000)
        let cards = (0..<40).map { _ in Self.card(stoppedAt: tied, state: .ready(Self.successDigest)) }

        let firstPass = cards.sorted(by: CanvasStore.newerFirst).map(\.id)
        // Feed the same set in a different input order: a total order gives
        // the same result, a merely-weak one need not.
        let secondPass = cards.reversed().sorted(by: CanvasStore.newerFirst).map(\.id)

        #expect(firstPass == secondPass, "the order of tied cards must not depend on the order they arrived in")
        #expect(Set(firstPass).count == cards.count, "precondition: the fixture has distinct cards")
    }

    /// Abandonment and replay must measure "earliest" with the same clock.
    ///
    /// Both work from the earliest end: replay tries the earliest-enqueued
    /// card first, and abandonment gives up on the earliest first — that
    /// pairing is deliberate, because it means replay reaches a card before
    /// abandonment does and usually wins the race. But replay keys on
    /// `resolvedAt` (enqueue order) while abandonment keyed on `stoppedAt`,
    /// and those disagree whenever extraction times differ. A turn that
    /// stopped first but took longest to extract was therefore abandoned as
    /// "earliest" while replay had it queued last — given up on for being
    /// old by a clock replay does not use.
    @Test("abandonment measures oldest by enqueue order, the same clock replay uses")
    func abandonmentMeasuresAgeByEnqueueOrderNotStopOrder() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        // Stopped FIRST of everything, but took by far the longest to
        // extract, so it was enqueued LAST. By stop time it is the obvious
        // victim; by enqueue order — the order replay actually works in —
        // it is the newest thing here and must be kept.
        let stoppedFirstResolvedLast = UUID()
        _ = try store.upsert(Self.card(
            id: stoppedFirstResolvedLast,
            stoppedAt: Date(timeIntervalSince1970: 1_000_000),
            state: .ready(Self.successDigest),
            resolvedAt: Date(timeIntervalSince1970: 9_000_000)
        ))

        let total = CanvasStore.maxCards + CanvasStore.maxUnconfirmedRetained + 5
        for index in 1...total {
            let at = Date(timeIntervalSince1970: 2_000_000 + Double(index))
            _ = try store.upsert(Self.card(stoppedAt: at, state: .ready(Self.successDigest), resolvedAt: at))
        }

        let reloaded = try store.load(sessionID: "s1")
        let survivor = reloaded.first { $0.id == stoppedFirstResolvedLast }
        #expect(survivor != nil, "the card must still be retained at all")
        #expect(
            survivor?.factsAbandonedAt == nil,
            "the last card replay will reach should be the last given up on; keying abandonment on stoppedAt makes it the first"
        )
    }

    // MARK: - Deleting a board takes its cards with it (VOI-104)

    @Test("purging a session removes its card file and says how many cards went")
    func purgeRemovesTheSessionsFile() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)

        _ = try store.upsert(Self.card(sessionID: "s1", stoppedAt: Date(timeIntervalSince1970: 1_000_000)))
        _ = try store.upsert(Self.card(sessionID: "s1", stoppedAt: Date(timeIntervalSince1970: 2_000_000)))
        _ = try store.upsert(Self.card(sessionID: "s2"))

        #expect(try store.purge(sessionID: "s1") == 2)
        #expect(!FileManager.default.fileExists(atPath: store.url(for: "s1").path))
        #expect(try store.load(sessionID: "s1").isEmpty)
        #expect(try store.load(sessionID: "s2").count == 1, "another session keeps its cards")
    }

    @Test("purging a session nothing was ever written for is a no-op, not an error")
    func purgingAnUnknownSession() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)
        #expect(try store.purge(sessionID: "never-seen") == 0)
    }

    @Test("purging leaves no lock file behind for the session either")
    func purgeRemovesTheLock() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CanvasStore(directory: dir)
        _ = try store.upsert(Self.card(sessionID: "s1"))
        _ = try store.purge(sessionID: "s1")

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("s1") }
        #expect(leftovers.isEmpty, "left behind: \(leftovers)")
    }
}
