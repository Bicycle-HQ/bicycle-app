import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Work

/// `FactStorePass.swift` -- and the `OutcomeCoordinator` wiring that feeds it -- shipped with zero tests.
extension ProcessGlobalStateTests {

@MainActor
struct FactStorePassTests {

    // MARK: - Shared fixtures

    private static func tempDirectory(_ label: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("factstorepass-\(label)-\(UUID().uuidString)", isDirectory: true)
    }

    /// A `Digest` with every required field filled in something innocuous, so a test only has to state the
    /// fields it actually cares about.
    private static func digest(
        summary: String,
        changes: [String] = [],
        verification: String = "",
        blockers: [String] = [],
        metadataOps: [MetadataOp] = [],
        metadataOpIssues: [String] = []
    ) -> Digest {
        Digest(
            summary: summary,
            changes: changes,
            verification: verification,
            nextSteps: [],
            blockers: blockers,
            completionStatus: .completed,
            verificationStatus: .verifiedByEvidence,
            evidence: [],
            evidenceUnverified: [],
            metadataOps: metadataOps,
            metadataOpIssues: metadataOpIssues
        )
    }

    /// A thread-safe accumulator for `FactStorePass.onIssue`, which is `@Sendable` -- a plain captured `var
    /// [String]` cannot cross that closure's Sendable boundary under Swift 6 strict concurrency, so every
    /// test that needs to observe issues goes through this instead.
    private final class IssueSink: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var messages: [String] = []
        func record(_ text: String) {
            lock.lock(); defer { lock.unlock() }
            messages.append(text)
        }
    }

    /// A thread-safe accumulator for `ProcessRunner.addLaunchObserver`, whose observer closure is `@Sendable`
    /// and can be invoked from whatever thread actually launches the subprocess -- same shape as `IssueSink`
    /// above, for the same reason.
    private final class LaunchCapture: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var events: [ProcessRunner.LaunchEvent] = []
        func record(_ event: ProcessRunner.LaunchEvent) {
            lock.lock(); defer { lock.unlock() }
            events.append(event)
        }
    }

    // MARK: - AC5: a dispatched turn's summary survives the transcript being deleted

    /// End to end through the REAL seam: a real fixture transcript is written, a dispatch is correlated
    /// through `DispatchTracker` and `OutcomeCoordinator.handle`, and the injected extractor deletes the
    /// transcript file BEFORE returning its (pre-produced, sentinel-carrying) digest -- so `finish` and the
    /// fact-store write that follows it have nothing to re-read even if they tried.
    @Test("dispatched turn appends a summary through the coordinator with the transcript deleted")
    func dispatchedTurnAppendsASummaryThroughTheCoordinatorWithTheTranscriptDeleted() async throws {
        let workDir = Self.tempDirectory("dispatched")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let transcript = workDir.appendingPathComponent("session.jsonl")
        let sessionID = "s-dispatched-1"
        let promptID = "prompt-disp-1"
        let token = Dispatcher.newToken()
        let brief = "add a rate limiter"

        // Shaped exactly as Claude Code writes a socket-injected turn -- mirrors
        // StopEventSpoolTests.realPayloadCompletesADispatch, the one place in this suite already proven to
        // correlate for real.
        let record: [String: Any] = [
            "type": "user", "promptId": promptID,
            "promptSource": "system", "origin": ["kind": "peer", "from": "unknown"],
            "uuid": "root-uuid-1",
            "message": ["role": "user",
                        "content": "Another Claude session sent a message:\n"
                                 + brief + Dispatcher.trailer(token: token)],
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: transcript, options: .atomic)

        let tracker = DispatchTracker()
        tracker.record(sessionID: sessionID, brief: brief, token: token, transcriptOffset: 0)

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let cardsDir = workDir.appendingPathComponent("cards")
        let issueSink = IssueSink()
        let pass = FactStorePass(
            store: FactStore(directory: factsDir),
            cache: MetadataCache(directory: cacheDir),
            onIssue: { issueSink.record($0) }
        )

        let sentinel = "SENTINEL-DIGEST-4b2e"
        let readyDigest = Self.digest(
            summary: "did the thing \(sentinel)", changes: ["touched one file"], verification: "ran the suite"
        )

        // Deletes the transcript BEFORE the "extraction" hands its result back to the coordinator -- the
        // discriminating move this test exists to make.
        let extractor: OutcomeCoordinator.Extractor = { window in
            try? FileManager.default.removeItem(atPath: window.transcriptPath)
            return .success(readyDigest)
        }

        let coordinator = OutcomeCoordinator(
            tracker: tracker,
            store: CanvasStore(directory: cardsDir),
            extractor: extractor,
            facts: pass
        )

        let event = StopEvent(
            sessionID: sessionID,
            cwd: workDir.path,
            transcriptPath: transcript.path,
            promptID: promptID,
            receivedAt: Date(),
            transcriptEndOffset: nil,
            lastAssistantMessage: nil
        )

        // `finish` runs asynchronously (digestQueue, then a MainActor hop) -- bridge it through `onResolved`,
        // never a sleep or a poll.
        let resolvedCard: OutcomeCard = await withCheckedContinuation { continuation in
            coordinator.onResolved = { card in continuation.resume(returning: card) }
            coordinator.handle(event, promptIDForToken: { path, tok, offset in
                TranscriptScanner.promptID(inTranscriptAt: path, matchingToken: tok, after: offset)
            })
        }

        guard case .ready = resolvedCard.state else {
            Issue.record("expected the card to resolve .ready, got \(resolvedCard.state)")
            return
        }

        coordinator.drainFactWork()

        #expect(!FileManager.default.fileExists(atPath: transcript.path), "precondition: the transcript really is gone")
        #expect(issueSink.messages.isEmpty, "the pass recorded an error: \(issueSink.messages)")

        let doc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(doc.summaries.count == 1, "expected exactly one summary for this turn")
        guard let summary = doc.summaries.first else {
            Issue.record("no summary was recorded")
            return
        }
        #expect(summary.kind == .dispatched)
        #expect(summary.text.contains(sentinel), "the summary must come from the digest, not the (deleted) transcript")
    }

    // MARK: - AC6: the typed tier reads last_assistant_message and spawns nothing

    /// A real Stop payload, parsed by the real `StopEventWatcher`, driven through `OutcomeCoordinator.handle`
    /// with no dispatch pending (so only the typed tier can possibly fire) and an extractor that fails the
    /// test outright if it is ever called. That gauge has two blind spots that make it unfit here: it is a
    /// live count that goes back down, so another suite's reader (e.g. `RunnerIntegrationTests`, which spawns
    /// real subprocesses and runs in a separate `@Suite` Swift Testing is free to schedule concurrently --
    /// `.serialized` only serializes tests *within* a suite, never across suites) can exit during this test's
    /// own assertion window and cancel out a real increment this test's own call produced, netting to "no
    /// rise" even when one happened; and it is partitioned by label, so a spawn issued under any label other
    /// than the one read would never move it at all and would go entirely unobserved.
    @Test("typed turn appends from last assistant message and spawns nothing")
    func typedTurnAppendsFromLastAssistantMessageAndSpawnsNothing() throws {
        let workDir = Self.tempDirectory("typed")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let eventsDir = workDir.appendingPathComponent("events")
        try FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)

        let sentinel = "SENTINEL-TYPED-8ac1"
        let sessionID = "s-typed-1"
        let payload = StopEventSpoolTests.payload(sessionID, promptID: "prompt-typed-1", extra: "did the work \(sentinel)")

        var captured: [StopEvent] = []
        let watcher = StopEventWatcher(directory: eventsDir) { captured.append($0) }
        // start BEFORE publishing -- a file already on disk when start establishes its baseline is swept, not
        // delivered (see StopEventSpoolTests.preExistingEventsAreNotReplayed).
        watcher.start()
        try StopEventSpoolTests.publish(payload, in: eventsDir)
        watcher.drain()

        guard let event = captured.first else {
            Issue.record("the watcher never delivered the published event")
            return
        }
        #expect(
            event.lastAssistantMessage?.contains(sentinel) == true,
            "precondition: StopEvent.parse must carry last_assistant_message"
        )

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let cardsDir = workDir.appendingPathComponent("cards")
        let pass = FactStorePass(store: FactStore(directory: factsDir), cache: MetadataCache(directory: cacheDir))

        let coordinator = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: cardsDir),
            extractor: { _ in
                Issue.record("no dispatch was correlated -- the extractor must never run for a typed-only turn")
                return .failure(.binaryNotFound)
            },
            facts: pass
        )

        // Installed immediately before the call and removed immediately after, so it can only report launches
        // attributable to this test's own `handle`/`drainFactWork` -- see the doc comment above for why this,
        // and not `activeReaders(label:)`, is the assertion that cannot be masked by a concurrent suite.
        let launches = LaunchCapture()
        let observerToken = ProcessRunner.addLaunchObserver { launches.record($0) }
        defer { ProcessRunner.removeLaunchObserver(observerToken) }

        coordinator.handle(event, promptIDForToken: { _, _, _ in nil })
        coordinator.drainFactWork()

        #expect(
            launches.events.isEmpty,
            "a typed turn must never launch a subprocess, through any label -- but launched: \(launches.events)"
        )

        let doc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        let turnID = TurnIdentity.id(for: event)
        guard let summary = doc.summaries.first(where: { $0.turnID == turnID }) else {
            Issue.record("no summary recorded for this typed turn")
            return
        }
        #expect(summary.kind == .typed)
        #expect(summary.text.contains(sentinel))
    }

    // MARK: -: recordJobFinished forwards to the old two methods

    /// Records every completion `recordJobFinished` delivers.
    private final class OutcomeSink: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var outcomes: [JobRecordOutcome] = []
        func record(_ outcome: JobRecordOutcome) {
            lock.lock(); defer { lock.unlock() }
            outcomes.append(outcome)
        }
    }

    /// Phase 2 of the working-memory plan changes the call, not the write: the same dispatch and typed turn
    /// recorded through `recordJobFinished` must leave a document equal to the one `recordDispatched` and
    /// `recordTyped` leave, and a lookup must leave nothing.
    @Test("recordJobFinished writes exactly what recordDispatched and recordTyped write, and skips a lookup")
    func recordJobFinishedForwardsWithoutChangingTheWrite() throws {
        let workDir = Self.tempDirectory("job-forward")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let repoPath = workDir.path
        let cache = MetadataCache(directory: workDir.appendingPathComponent("cache"))
        try cache.store(MetadataBlock(productIntent: "seeded so the op applies"), forRepoPath: repoPath)
        let direct = FactStorePass(store: FactStore(directory: workDir.appendingPathComponent("direct")), cache: cache)
        let viaJob = FactStorePass(store: FactStore(directory: workDir.appendingPathComponent("job")), cache: cache)

        let sessionID = "s-job-forward"
        let dispatchedAt = Date(timeIntervalSince1970: 1_700_000_100)
        let typedAt = Date(timeIntervalSince1970: 1_700_000_200)
        let digest = Self.digest(
            summary: "added a limiter", changes: ["Limiter.swift"],
            metadataOps: [MetadataOp(kind: .add, field: "invariants", text: "limits hold", source: "README.md")]
        )
        let window = TurnWindow(transcriptPath: "/tmp/t.jsonl", startOffset: 0, endOffset: 10,
                                rootUUID: "r", promptID: "p-1")

        direct.recordDispatched(sessionID: sessionID, repoPath: repoPath, turnID: "turn-d", digest: digest, at: dispatchedAt)
        direct.recordTyped(sessionID: sessionID, repoPath: repoPath, turnID: "turn-t", message: "typed reply", at: typedAt)

        let sink = OutcomeSink()
        viaJob.recordJobFinished(
            BackgroundJobResult(boardID: UUID(), jobID: "turn-d", brief: "add a limiter", sessionID: sessionID,
                                repoPath: repoPath, finishedAt: dispatchedAt, content: .dispatch(digest, window)),
            completion: { sink.record($0) }
        )
        viaJob.recordJobFinished(
            BackgroundJobResult(boardID: nil, jobID: "turn-t", brief: "", sessionID: sessionID,
                                repoPath: repoPath, finishedAt: typedAt, content: .typed(message: "typed reply")),
            completion: { sink.record($0) }
        )
        #expect(sink.outcomes == [.saved, .saved])

        let directDoc = try FactStore(directory: workDir.appendingPathComponent("direct")).load(sessionID: sessionID)
        let jobDoc = try FactStore(directory: workDir.appendingPathComponent("job")).load(sessionID: sessionID)
        #expect(directDoc.summaries.count == 2, "precondition: the direct calls wrote both turns")
        #expect(jobDoc == directDoc)

        let lookupSession = "s-job-lookup"
        let lookupSink = OutcomeSink()
        viaJob.recordJobFinished(
            BackgroundJobResult(boardID: UUID(), jobID: UUID().uuidString.lowercased(), brief: "what calls X?",
                                sessionID: lookupSession, repoPath: repoPath, finishedAt: Date(),
                                content: .lookup(LookupAnswer(spoken: "two places", detail: "A and B"))),
            completion: { lookupSink.record($0) }
        )
        #expect(lookupSink.outcomes == [.skipped("fact store does not record lookups")])
        let lookupDoc = try FactStore(directory: workDir.appendingPathComponent("job")).load(sessionID: lookupSession)
        #expect(lookupDoc.summaries.isEmpty, "a lookup writes nothing to the session fact store")
        #expect(!FileManager.default.fileExists(
            atPath: workDir.appendingPathComponent("job").appendingPathComponent("\(lookupSession).json").path))
    }

    // MARK: - AC7: zero metadataOps leaves the rendered metadata byte-identical

    /// Ten `recordTyped` calls through the real pass, reloading through a FRESH `FactStore` instance and
    /// re-rendering after every one, asserting on `Data` -- never a normalised string -- against a baseline
    /// captured after the first turn seeded the document from a real cache.
    @Test("ten summary-only turns leave the rendered metadata byte identical")
    func tenSummaryOnlyTurnsLeaveTheRenderedMetadataByteIdentical() throws {
        let workDir = Self.tempDirectory("tenturns")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let repoPath = workDir.appendingPathComponent("repo").path
        let sessionID = "s-ten-turns"

        let cache = MetadataCache(directory: cacheDir)
        let seededBlock = MetadataBlock(
            productIntent: "a project that seeds its metadata once",
            architecture: [
                Entry(id: "arch-1", text: "a component boundary", source: "README.md", addedAt: "2024-01-01T00:00:00Z")
            ],
            keyDecisions: [
                Entry(id: "dec-1", text: "chose X over Y", source: "README.md", addedAt: "2024-01-01T00:00:00Z")
            ],
            invariants: [
                Entry(id: "inv-1", text: "must stay true", source: "README.md", addedAt: "2024-01-01T00:00:00Z")
            ],
            openQuestions: [
                Entry(id: "q-1", text: "still unresolved", source: "README.md", addedAt: "2024-01-01T00:00:00Z")
            ]
        )
        try cache.store(seededBlock, forRepoPath: repoPath)

        let pass = FactStorePass(store: FactStore(directory: factsDir), cache: cache)

        // Turn 0 seeds the document from the cache (pending -> cache) AND appends its own summary, in the
        // same locked transaction.
        pass.recordTyped(
            sessionID: sessionID, repoPath: repoPath, turnID: "turn-0", message: "turn 0",
            at: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let baselineDoc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(baselineDoc.metadataOrigin == .cache, "precondition: the document must have seeded from the cache")
        let baseline = Data(FactStoreRenderer.metadata(baselineDoc).utf8)

        for i in 1..<10 {
            pass.recordTyped(
                sessionID: sessionID, repoPath: repoPath, turnID: "turn-\(i)",
                message: "turn \(i) summary text, nothing metadata related",
                at: Date(timeIntervalSince1970: 1_700_000_000 + Double(i))
            )
            // A FRESH FactStore instance every time -- an implementation that caches or lazily repairs state
            // in one instance must not be able to hide behind reusing the same one.
            let freshStore = FactStore(directory: factsDir)
            let reloaded = try freshStore.load(sessionID: sessionID)
            let bytes = Data(FactStoreRenderer.metadata(reloaded).utf8)
            #expect(bytes == baseline, "metadata bytes changed after summary-only turn \(i)")
        }
    }

    // MARK: - AC10: FIFO eviction by measured rendered characters, never by turn count

    /// Thirteen turns through the real `recordDispatched`/`recordTyped` API: nine whose composed prose (via
    /// the real `summaryText(from:)`) exceeds `Caps.summaryEntry` and so is capped to exactly 4,000
    /// characters, four short ones.
    @Test("summary eviction is by measured characters, oldest first, through the real pass")
    func summaryEvictionIsByMeasuredCharactersOldestFirstThroughTheRealPass() throws {
        let workDir = Self.tempDirectory("eviction")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let pass = FactStorePass(store: FactStore(directory: factsDir), cache: MetadataCache(directory: cacheDir))
        let store = FactStore(directory: factsDir)
        let sessionID = "s-eviction"
        let repoPath = workDir.appendingPathComponent("repo").path

        // Nine long turns first (enough on their own to cross the 35,000 budget and force eviction), then
        // four short ones -- proving short turns neither escape the cap logic nor get evicted just for being
        // appended after the budget is already tight.
        let isShort: (Int) -> Bool = { $0 >= 9 }

        var insertedOrder: [String] = []

        for i in 0..<13 {
            let turnID = "turn-\(i)"
            let at = Date(timeIntervalSince1970: 1_700_000_000 + Double(i))

            if isShort(i) {
                pass.recordTyped(sessionID: sessionID, repoPath: repoPath, turnID: turnID, message: "short turn \(i)", at: at)
            } else {
                // Composed prose that exceeds Caps.summaryEntry (4,000) on its own, through the REAL
                // summaryText(from:) composition -- never a hand-built oversized summary.
                let longProse = String(repeating: "w", count: 4_500)
                let turnDigest = Self.digest(summary: "\(longProse) [\(turnID)]")
                pass.recordDispatched(sessionID: sessionID, repoPath: repoPath, turnID: turnID, digest: turnDigest, at: at)
            }
            insertedOrder.append(turnID)

            let doc = try store.load(sessionID: sessionID)
            guard let newest = doc.summaries.first(where: { $0.turnID == turnID }) else {
                Issue.record("the just-appended turn \(turnID) is missing immediately after its own append")
                continue
            }
            if !isShort(i) {
                #expect(
                    newest.text.count == FactStoreDocument.Caps.summaryEntry,
                    "long turn \(turnID) was not capped to exactly Caps.summaryEntry"
                )
                #expect(newest.shortened == true, "long turn \(turnID) must be flagged shortened")
            }
            #expect(doc.summaries.first?.turnID == turnID, "the newest turn must be first -- summaries are newest-first")

            let renderedCount = FactStoreRenderer.summaries(doc).count
            #expect(
                renderedCount <= FactStoreDocument.Budget.summaries,
                "rendered summaries (\(renderedCount)) exceeded the 35,000-character budget after turn \(i)"
            )

            let expectedSurvivors = Set(insertedOrder.suffix(doc.summaries.count))
            let actualSurvivors = Set(doc.summaries.map(\.turnID))
            #expect(
                actualSurvivors == expectedSurvivors,
                "survivors after turn \(i) were not precisely the newest by insertion order: got \(actualSurvivors), expected \(expectedSurvivors)"
            )
        }

        let finalDoc = try store.load(sessionID: sessionID)
        #expect(
            insertedOrder.count > finalDoc.summaries.count,
            "eviction never actually ran -- the scenario failed to cross the budget"
        )
    }

    // MARK: - AC13: the summary write and the metadata write are independent

    /// Five passes whose digests carry, respectively, an unknown-field op, an amend for an unknown entry id,
    /// a structurally invalid op (retire with no id), a raw parser diagnostic (`metadataOpIssues`, the
    /// element `parseDigest` could not even turn into a `MetadataOp`), and an op that would breach the
    /// metadata budget.
    @Test("a garbage metadata_ops payload still leaves the summary persisted and the failure visible")
    func aGarbageMetadataOpsPayloadStillLeavesTheSummaryPersistedAndTheFailureVisible() throws {
        // Case 1: an op naming a field that does not exist.
        try Self.runGarbageOpsCase(
            label: "unknown-field",
            digest: Self.digest(
                summary: "did something",
                metadataOps: [MetadataOp(kind: .add, field: "not_a_real_field", text: "x", source: "README.md")]
            )
        ) { outcomes in
            guard let first = outcomes.first, case let .rejected(_, reason) = first, reason == .unknownField else {
                Issue.record("expected .rejected(.unknownField); got \(outcomes)")
                return
            }
        }

        // Case 2: an amend for an unknown entry id.
        try Self.runGarbageOpsCase(
            label: "unknown-entry",
            digest: Self.digest(
                summary: "did something else",
                metadataOps: [MetadataOp(kind: .amend, field: "invariants", id: "no-such-id", text: "x", source: "README.md")]
            )
        ) { outcomes in
            guard let first = outcomes.first, case let .rejected(_, reason) = first, reason == .unknownEntry else {
                Issue.record("expected .rejected(.unknownEntry); got \(outcomes)")
                return
            }
        }

        // Case 3: a structurally invalid op -- retire with no id.
        try Self.runGarbageOpsCase(
            label: "missing-id",
            digest: Self.digest(
                summary: "did a third thing",
                metadataOps: [MetadataOp(kind: .retire, field: "invariants", id: nil, text: "some reason", source: "README.md")]
            )
        ) { outcomes in
            guard let first = outcomes.first, case let .rejected(_, reason) = first, reason == .missingID else {
                Issue.record("expected .rejected(.missingID); got \(outcomes)")
                return
            }
        }

        // Case 4: a raw parser diagnostic -- an element `parseDigest` could not even turn into a `MetadataOp`.
        try Self.runGarbageOpsCase(
            label: "malformed-op",
            digest: Self.digest(
                summary: "did a fourth thing",
                metadataOpIssues: ["metadata_ops[1] was not an object"]
            )
        ) { outcomes in
            guard let first = outcomes.first, case let .rejected(op, reason) = first,
                  case let .malformedOp(detail) = reason else {
                Issue.record("expected .rejected(.malformedOp); got \(outcomes)")
                return
            }
            #expect(op.field.isEmpty, "the placeholder op for a parser diagnostic carries no real field")
            #expect(detail.contains("1"), "the diagnostic must name the offending index")
        }

        // Case 5: an op that would breach the metadata budget -- requires the document to already be
        // near-budget, seeded from a real cache.
        try Self.runOverBudgetGarbageOpsCase()

        // Separately: a Digest encoded WITHOUT metadata_ops/metadata_op_issues (the shape of every card
        // already on disk) must still decode, with both fields empty -- the only coverage DigestExtractor's
        // new fields get on a file that has no tests of its own.
        let legacyJSON = """
        {
            "summary": "legacy card, no metadata fields at all",
            "changes": [],
            "verification": "",
            "next_steps": [],
            "blockers": [],
            "completion_status": "completed",
            "verification_status": "verified_by_evidence",
            "evidence": []
        }
        """
        let decoded = try JSONDecoder().decode(Digest.self, from: Data(legacyJSON.utf8))
        #expect(decoded.metadataOps.isEmpty, "a Digest encoded without metadata_ops must decode with an empty array, not fail")
        #expect(
            decoded.metadataOpIssues.isEmpty,
            "a Digest encoded without metadata_op_issues must decode with an empty array, not fail"
        )
    }

    // MARK: - Finding 1: ops judged while metadataOrigin is .pending must be deferred and replayed, never lost

    /// Reproduces the round-2 reviewer's exact scenario: on a fresh repo, initialization starts at `send`,
    /// but the dispatched turn's digest resolves BEFORE the repo cache is written -- so `document.
    /// metadataOrigin` is still `.pending` when its ops are judged.
    @Test("a metadata op judged while the repo cache is still pending is deferred, then replayed once the cache lands -- never resubmitted")
    func aMetadataOpJudgedWhileTheRepoCacheIsStillPendingIsDeferredThenReplayed() throws {
        let workDir = Self.tempDirectory("pending-seed")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let repoPath = workDir.appendingPathComponent("repo").path
        let sessionID = "s-pending-seed"

        let issueSink1 = IssueSink()
        // Stands in for the FIRST app launch: no cache file exists yet at `repoPath` when turn 1 dispatches,
        // so `seedOrUpgrade` finds a cache miss and leaves `document.metadataOrigin == .pending`.
        let pass1 = FactStorePass(
            store: FactStore(directory: factsDir), cache: MetadataCache(directory: cacheDir),
            onIssue: { issueSink1.record($0) }
        )

        let invariantOp = MetadataOp(kind: .add, field: "invariants", text: "must stay true", source: "README.md")
        let badOp = MetadataOp(kind: .add, field: "not_a_real_field", text: "x", source: "README.md")
        let turn1Digest = Self.digest(summary: "turn one", metadataOps: [invariantOp, badOp])
        let result1 = pass1.recordDispatched(
            sessionID: sessionID, repoPath: repoPath, turnID: "turn-1", digest: turn1Digest, at: Date()
        )

        #expect(
            result1.opOutcomes.isEmpty,
            "an op that cannot yet be judged must not be reported as judged (applied OR rejected) this turn: got \(result1.opOutcomes)"
        )
        #expect(
            issueSink1.messages.isEmpty,
            "an ordinary deferral (queue nowhere near its bound) must not itself be reported as an issue: \(issueSink1.messages)"
        )

        let pendingDoc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(pendingDoc.metadataOrigin == .pending, "precondition: the repo cache has not seeded yet")
        #expect(
            pendingDoc.pendingMetadataOps.map(\.op) == [invariantOp, badOp],
            "both ops must be durably queued on the document itself, in order: got \(pendingDoc.pendingMetadataOps)"
        )
        #expect(
            pendingDoc.summaries.contains { $0.turnID == "turn-1" },
            "the summary write is independent of the deferred ops and must still have landed"
        )

        // Async initialization now "completes": the repo cache is written.
        let realBlock = MetadataBlock(productIntent: "the real seeded project")
        try MetadataCache(directory: cacheDir).store(realBlock, forRepoPath: repoPath)

        // Simulate a relaunch: a brand new trio, sharing nothing in memory with pass1 -- everything it knows
        // about turn 1's deferred ops comes from what pass1 persisted to disk.
        let issueSink2 = IssueSink()
        let pass2 = FactStorePass(
            store: FactStore(directory: factsDir), cache: MetadataCache(directory: cacheDir),
            onIssue: { issueSink2.record($0) }
        )

        // Turn 2 carries NO metadata ops of its own -- a plain typed turn.
        pass2.recordTyped(sessionID: sessionID, repoPath: repoPath, turnID: "turn-2", message: "turn two", at: Date())

        let doc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(doc.metadataOrigin == .cache, "the document should now be seeded from the real cache")
        #expect(doc.pendingMetadataOps.isEmpty, "the deferred queue must be drained once it can be judged for real")
        #expect(
            doc.metadata.invariants.contains { $0.text == "must stay true" },
            "the valid deferred op must have applied automatically on replay -- turn 2 never resubmitted it"
        )
        #expect(
            issueSink2.messages.contains { $0.contains("not_a_real_field") },
            "the genuinely invalid deferred op must still be rejected and reported on replay, not silently dropped: \(issueSink2.messages)"
        )

        // And it must survive a THIRD turn's own seedOrUpgrade call.
        pass2.recordTyped(sessionID: sessionID, repoPath: repoPath, turnID: "turn-3", message: "turn three", at: Date())
        let finalDoc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(
            finalDoc.metadata.invariants.contains { $0.text == "must stay true" },
            "the replayed op must survive a later turn's own seedOrUpgrade, same as any other applied op"
        )
    }

    // MARK: - Finding 1: the deferred-ops queue cannot grow without limit

    /// A repo that never initializes (no cache ever written) must not let its deferred-ops queue grow forever.
    @Test("the deferred metadata-ops queue is bounded, and the oldest entries are dropped -- and reported -- once it is full")
    func theDeferredMetadataOpsQueueIsBoundedAndReportsWhatItDrops() throws {
        let workDir = Self.tempDirectory("pending-seed-bound")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let repoPath = workDir.appendingPathComponent("repo-never-initializes").path
        let sessionID = "s-pending-seed-bound"

        let issueSink = IssueSink()
        let pass = FactStorePass(
            store: FactStore(directory: factsDir), cache: MetadataCache(directory: cacheDir),
            onIssue: { issueSink.record($0) }
        )

        let overflow = FactStoreDocument.Budget.deferredMetadataOps + 5
        for i in 0..<overflow {
            let op = MetadataOp(kind: .add, field: "invariants", text: "invariant \(i)", source: "README.md")
            let digest = Self.digest(summary: "turn \(i)", metadataOps: [op])
            pass.recordDispatched(sessionID: sessionID, repoPath: repoPath, turnID: "turn-\(i)", digest: digest, at: Date())
        }

        let doc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(
            doc.pendingMetadataOps.count == FactStoreDocument.Budget.deferredMetadataOps,
            "the queue must never exceed its bound: got \(doc.pendingMetadataOps.count)"
        )
        let expectedSurvivingTexts = Set((5..<overflow).map { "invariant \($0)" })
        let actualSurvivingTexts = Set(doc.pendingMetadataOps.map { $0.op.text ?? "" })
        #expect(
            actualSurvivingTexts == expectedSurvivingTexts,
            "the oldest entries must be the ones dropped, not an arbitrary subset"
        )
        #expect(
            issueSink.messages.contains { $0.contains("dropped") },
            "every drop at the bound must be reported through onIssue, not silent: \(issueSink.messages)"
        )
    }

    // MARK: - Finding 1: a document written before pendingMetadataOps existed must still decode

    /// A hand-written `FactStoreDocument` JSON payload, exactly the shape every document on disk before this
    /// fix had -- no `pendingMetadataOps` key at all -- must still decode, with an empty queue, rather than
    /// failing to decode.
    @Test("a FactStoreDocument written before pendingMetadataOps existed still decodes, with an empty queue")
    func aFactStoreDocumentWrittenBeforePendingMetadataOpsExistedStillDecodes() throws {
        let legacyJSON = """
        {
            "v": 1,
            "metadata": {
                "productIntent": "a project written before this field existed",
                "architecture": [], "keyDecisions": [], "invariants": [], "openQuestions": []
            },
            "summaries": [],
            "sessionID": "s-legacy",
            "repoPath": "/tmp/legacy-repo",
            "metadataOrigin": "cache"
        }
        """
        let decoded = try JSONDecoder().decode(FactStoreDocument.self, from: Data(legacyJSON.utf8))
        #expect(decoded.pendingMetadataOps.isEmpty, "a document with no pendingMetadataOps key must decode with an empty queue, not fail")
        #expect(decoded.sessionID == "s-legacy", "the rest of the document must decode normally")
    }

    // MARK: - Finding 2: the turn-identity fallback must not depend on in-memory state that resets across a relaunch

    /// `TurnIdentity.id(for:)` must be a PURE function of its inputs -- no hidden, process-scoped counter
    /// contributing to its output.
    @Test("TurnIdentity.id(for:) is a pure function -- identical inputs always produce the identical id, with no hidden process-scoped counter")
    func turnIdentityIDIsPureWithNoHiddenProcessScopedCounter() {
        let event = StopEvent(
            sessionID: "s-pure", cwd: "", transcriptPath: "", promptID: "",
            receivedAt: Date(timeIntervalSince1970: 1_700_000_000.123), transcriptEndOffset: nil, lastAssistantMessage: "x"
        )
        let first = TurnIdentity.id(for: event)
        let second = TurnIdentity.id(for: event)
        #expect(
            first == second,
            "identical inputs must produce the identical id -- a resettable counter would make this flaky across process boundaries"
        )
    }

    /// `appendSummary` -- not `TurnIdentity` -- is what must now guarantee neither turn is lost: on a same-id
    /// collision that is not a legitimate typed-upgrades-to-dispatched (or dispatched-stays-dispatched) case,
    /// and whose content genuinely differs, the newer turn is persisted under a disambiguated id chosen by
    /// scanning the document's OWN already-persisted summaries -- never an in-memory counter.
    @Test("two distinct turns that resolve to the identical fallback turnID (as a reset counter would produce across a relaunch) are both recorded")
    func twoDistinctTurnsResolvingToTheIdenticalFallbackTurnIDAreBothRecorded() throws {
        let workDir = Self.tempDirectory("fallback-collision")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let sessionID = "s-fallback-collision"
        let sameInstant = Date(timeIntervalSince1970: 1_700_000_000.123)

        let event1 = StopEvent(
            sessionID: sessionID, cwd: "", transcriptPath: "", promptID: "",
            receivedAt: sameInstant, transcriptEndOffset: nil, lastAssistantMessage: "first turn"
        )
        // event2's own id would legitimately equal `sharedID` too (same session, same double-fallback shape,
        // same instant) -- reusing it directly is the faithful in-process stand-in for what a reset counter
        // emits post-relaunch.
        let sharedID = TurnIdentity.id(for: event1)

        let pass = FactStorePass(store: FactStore(directory: factsDir), cache: MetadataCache(directory: cacheDir))
        pass.recordTyped(sessionID: sessionID, repoPath: nil, turnID: sharedID, message: "first turn", at: sameInstant)
        pass.recordTyped(
            sessionID: sessionID, repoPath: nil, turnID: sharedID,
            message: "second turn, genuinely different content", at: sameInstant
        )

        let doc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(doc.summaries.count == 2, "both turns must be recorded -- the second must not be dropped as a duplicate of the first")
        #expect(
            doc.summaries.contains { $0.text.contains("second turn") },
            "the second turn's own content must actually be present, not merely counted"
        )
        #expect(doc.summaries.contains { $0.turnID == sharedID }, "the first turn keeps its original id")
        #expect(
            doc.summaries.contains { $0.turnID != sharedID },
            "the second turn must be persisted under a disambiguated id, not silently coalesced into the first"
        )

        // A genuine retry of the identical turn (same id, same content) must still dedupe exactly as before
        // -- disambiguation is for CONTENT collisions, not for idempotent redelivery.
        pass.recordTyped(sessionID: sessionID, repoPath: nil, turnID: sharedID, message: "first turn", at: sameInstant)
        let dedupedDoc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(
            dedupedDoc.summaries.count == 2,
            "an identical redelivery of an already-recorded turn must still be deduped, not disambiguated again"
        )
    }

    /// Shared machinery for cases 1-4 above: run one `recordDispatched` call carrying a garbage op (or op
    /// issue), and assert the three invariants every one of them must satisfy.
    private static func runGarbageOpsCase(
        label: String,
        digest: Digest,
        verify: ([MetadataOpOutcome]) -> Void
    ) throws {
        let workDir = Self.tempDirectory("garbage-\(label)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let store = FactStore(directory: factsDir)
        let issueSink = IssueSink()
        let cache = MetadataCache(directory: cacheDir)
        let pass = FactStorePass(
            store: store, cache: cache, onIssue: { issueSink.record($0) }
        )

        let sessionID = "s-garbage-\(label)"
        let repoPath = workDir.appendingPathComponent("repo").path
        let turnID = "turn-\(label)"

        try cache.store(MetadataBlock(productIntent: "a seeded project, so the applier -- not the pending guard -- judges these ops"), forRepoPath: repoPath)

        let before = try store.load(sessionID: sessionID).summaries.count

        let result = pass.recordDispatched(sessionID: sessionID, repoPath: repoPath, turnID: turnID, digest: digest, at: Date())

        #expect(!result.opOutcomes.isEmpty, "\(label): expected at least one op outcome")
        verify(result.opOutcomes)

        // The failure must ALSO be visible on the onIssue sink -- never swallowed silently even though the
        // summary still landed.
        #expect(!issueSink.messages.isEmpty, "\(label): the failure never reached onIssue")

        // The summary write is an INDEPENDENT transaction: it must survive this op failure and still be there
        // after a reload through a fresh store.
        let reloaded = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(
            reloaded.summaries.count == before + 1,
            "\(label): the summary count must grow by exactly one despite the op failure"
        )
        #expect(
            reloaded.summaries.contains { $0.turnID == turnID },
            "\(label): the turn's summary did not survive the reload"
        )
    }

    /// Case 5's own setup: fill a `MetadataBlock` to just under `Budget.metadata` (mirroring
    /// `MetadataOpsTests.fillJustUnderBudget`), seed it as this repo's cache, then submit an `add` that would
    /// push the rendered metadata over budget.
    private static func runOverBudgetGarbageOpsCase() throws {
        let workDir = Self.tempDirectory("garbage-over-budget")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let repoPath = workDir.appendingPathComponent("repo").path
        let sessionID = "s-garbage-over-budget"
        let turnID = "turn-over-budget"

        var block = MetadataBlock(productIntent: "an over-budget project")
        var counter = 0
        while true {
            let entry = Entry(
                id: "arch-fill-\(counter)", text: String(repeating: "f", count: 20),
                source: "inferred", addedAt: "2024-01-01T00:00:00Z", shortened: false
            )
            var trial = block
            trial.architecture.append(entry)
            let measuring = FactStoreDocument(sessionID: "measure", repoPath: "", metadata: trial, metadataOrigin: .cache)
            if FactStoreRenderer.metadata(measuring).count > FactStoreDocument.Budget.metadata - 60 {
                break
            }
            block = trial
            counter += 1
        }
        let cache = MetadataCache(directory: cacheDir)
        try cache.store(block, forRepoPath: repoPath)

        let issueSink = IssueSink()
        let pass = FactStorePass(
            store: FactStore(directory: factsDir), cache: cache, onIssue: { issueSink.record($0) }
        )
        let store = FactStore(directory: factsDir)
        let before = try store.load(sessionID: sessionID).summaries.count

        let addOp = MetadataOp(kind: .add, field: "architecture", text: String(repeating: "y", count: 500), source: "README.md")
        let overBudgetDigest = Self.digest(summary: "did a fifth thing", metadataOps: [addOp])

        let result = pass.recordDispatched(
            sessionID: sessionID, repoPath: repoPath, turnID: turnID, digest: overBudgetDigest, at: Date()
        )

        guard let first = result.opOutcomes.first, case let .rejected(_, reason) = first, reason == .wouldExceedBudget else {
            Issue.record("expected .rejected(.wouldExceedBudget); got \(result.opOutcomes)")
            return
        }
        #expect(!issueSink.messages.isEmpty, "the over-budget rejection never reached onIssue")

        let reloaded = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(
            reloaded.summaries.count == before + 1,
            "the summary count must grow by exactly one despite the over-budget op"
        )
        #expect(reloaded.summaries.contains { $0.turnID == turnID }, "the summary did not survive the reload")
    }
}

}
