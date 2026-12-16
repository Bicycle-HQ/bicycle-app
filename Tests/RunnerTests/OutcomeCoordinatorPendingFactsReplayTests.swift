import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Work

/// See `OutcomeCoordinator`'s own top-level doc comment for the full design.
@MainActor
struct OutcomeCoordinatorPendingFactsReplayTests {

    private static func tempDirectory(_ label: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("outcomereplay-\(label)-\(UUID().uuidString)", isDirectory: true)
    }

    /// `DispatchSemaphore.wait` is unavailable directly inside an `async` function body (it would block the
    /// underlying cooperative thread) -- this `nonisolated`, non-`async` wrapper is the sanctioned way to
    /// still block a background thread on one from a test that is itself `async` only because it also awaits
    /// `correlateDispatchedTurn`.
    private nonisolated func blockingWait(_ semaphore: DispatchSemaphore, timeout: TimeInterval) -> Bool {
        semaphore.wait(timeout: .now() + timeout) == .success
    }

    /// A `Digest` with every required field filled in something innocuous. `nonisolated`: constructed inside
    /// `extractor`, a `@Sendable` closure `OutcomeCoordinator` invokes off the main actor.
    private nonisolated static func digest(summary: String, metadataOps: [MetadataOp] = []) -> Digest {
        Digest(
            summary: summary, changes: [], verification: "", nextSteps: [], blockers: [],
            completionStatus: .completed, verificationStatus: .verifiedByEvidence,
            evidence: [], evidenceUnverified: [], metadataOps: metadataOps
        )
    }

    /// Builds an already-`.ready` card directly through `CanvasStore` -- standing in for a card a PREVIOUS
    /// launch already resolved and persisted (see `OutcomeCoordinator.finish`'s ordering: the card is always
    /// durable before its fact-store write is even scheduled) -- without needing to drive the full
    /// correlation dance just to get one on disk.
    @discardableResult
    private func seedReadyCard(
        in store: CanvasStore, sessionID: String, repoPath: String, summary: String,
        metadataOps: [MetadataOp] = [], factsRecordedAt: Date? = nil, boardID: UUID? = nil
    ) throws -> OutcomeCard {
        let card = OutcomeCard(
            sessionID: sessionID,
            repoPath: repoPath,
            sessionName: "a test session",
            briefExcerpt: "make a small change",
            window: TurnWindow(
                transcriptPath: "/tmp/does-not-matter.jsonl", startOffset: 0, endOffset: 128,
                rootUUID: "root-1", promptID: "prompt-\(sessionID)"
            ),
            dispatchedAt: Date(timeIntervalSince1970: 1_700_000_000),
            stoppedAt: Date(timeIntervalSince1970: 1_700_000_020),
            resolvedAt: Date(timeIntervalSince1970: 1_700_000_021),
            state: .ready(Self.digest(summary: summary, metadataOps: metadataOps)),
            factsRecordedAt: factsRecordedAt,
            boardID: boardID
        )
        try store.upsert(card)
        return card
    }

    /// Records every call it receives — stands in for the SAME fact store on a fresh launch, confirming
    /// whether a write actually reached it.
    private final class RecordingFacts: FactStoreWriting, @unchecked Sendable {
        private let lock = NSLock()
        private var _dispatchedTurnIDs: [String] = []
        private var _typedTurnIDs: [String] = []

        var dispatchedTurnIDs: [String] { lock.lock(); defer { lock.unlock() }; return _dispatchedTurnIDs }
        var typedTurnIDs: [String] { lock.lock(); defer { lock.unlock() }; return _typedTurnIDs }

        func recordDispatched(
            sessionID: String, repoPath: String?, turnID: String, digest: Digest, at: Date
        ) -> FactStorePass.PassResult {
            lock.lock(); _dispatchedTurnIDs.append(turnID); lock.unlock()
            return FactStorePass.PassResult()
        }

        func recordTyped(
            sessionID: String, repoPath: String?, turnID: String, message: String, at: Date
        ) -> FactStorePass.PassResult {
            lock.lock(); _typedTurnIDs.append(turnID); lock.unlock()
            return FactStorePass.PassResult()
        }

        private var _jobs: [BackgroundJobResult] = []
        var jobs: [BackgroundJobResult] { lock.lock(); defer { lock.unlock() }; return _jobs }

        func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
            lock.lock(); _jobs.append(job); lock.unlock()
            forwardJobToRecordMethods(job, completion: completion)
        }
    }

    // MARK: - Reconstruction fires for an unconfirmed card, and stamps factsRecordedAt

    /// The core of the new design: a `.ready` card left over from a previous launch, with `factsRecordedAt ==
    /// nil` (its write was scheduled but never confirmed before that launch ended), must have its fact-store
    /// write reconstructed by the NEXT launch's `loadFromDisk` — with no ledger anywhere in the picture —
    /// and, on success, have `factsRecordedAt` stamped and persisted.
    @Test("a ready card whose fact write was never confirmed is reconstructed at the next launch, and factsRecordedAt is stamped")
    func unconfirmedReadyCardIsReconstructedAtNextLaunch() async throws {
        let workDir = Self.tempDirectory("reconstruct")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let store = CanvasStore(directory: cardsDir)
        let sessionID = "s-reconstruct"
        let sentinel = "SENTINEL-RECONSTRUCT-7ab1"
        let seeded = try seedReadyCard(in: store, sessionID: sessionID, repoPath: workDir.path, summary: sentinel)

        let recordingFacts = RecordingFacts()
        let launch2 = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: recordingFacts
        )
        // `drainFactWork` alone only guarantees `factQueue`'s own synchronous work has run -- stamping
        // `factsRecordedAt` is a SEPARATE `Task { @MainActor in ... }` hop off that queue
        // (`markFactsRecorded`), mirroring how `recordStoreFailure`'s `storeErrors` update always has been.
        // Waiting on `factWorkDidFinish` -- enqueued on the main actor strictly AFTER that hop, from the same
        // closure -- is what actually guarantees the stamp has landed by the time this resumes.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            launch2.factWorkDidFinish = { _ in continuation.resume() }
            launch2.loadFromDisk()
        }
        launch2.drainFactWork()

        let expectedTurnID = TurnIdentity.id(for: seeded.window, sessionID: sessionID)
        #expect(
            recordingFacts.dispatchedTurnIDs.contains(expectedTurnID),
            "expected the next launch to reconstruct the never-confirmed write from the card alone, no ledger involved"
        )

        let reloaded = try CanvasStore(directory: cardsDir).load(sessionID: sessionID)
        guard let reloadedCard = reloaded.first(where: { $0.id == seeded.id }) else {
            Issue.record("the reconstructed card is missing after reload")
            return
        }
        #expect(reloadedCard.factsRecordedAt != nil, "a successful reconstruction must stamp and persist factsRecordedAt")
    }

    /// The other half: a `.ready` card whose write already landed (`factsRecordedAt` already set from a
    /// previous confirmation) must NOT be redundantly re-recorded — `reconstructUnrecordedFacts` skips it
    /// entirely rather than relying on `FactStoreWriting`'s own idempotence to catch a call it never needed
    /// to make.
    @Test("a ready card whose fact write already landed is not re-recorded at the next launch")
    func alreadyConfirmedReadyCardIsNotReRecorded() throws {
        let workDir = Self.tempDirectory("already-confirmed")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let store = CanvasStore(directory: cardsDir)
        try seedReadyCard(
            in: store, sessionID: "s-already-confirmed", repoPath: workDir.path,
            summary: "already recorded", factsRecordedAt: Date()
        )

        let recordingFacts = RecordingFacts()
        let launch2 = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: recordingFacts
        )
        launch2.loadFromDisk()
        launch2.drainFactWork()

        #expect(
            recordingFacts.dispatchedTurnIDs.isEmpty,
            "a card whose write already landed must never be redundantly reconstructed: got \(recordingFacts.dispatchedTurnIDs)"
        )
    }

    // MARK: - A failed write leaves the card unconfirmed, so the NEXT launch naturally retries it

    /// A `FactStoreWriting` stub whose FIRST call for the process's lifetime fails with a `storeFailure`
    /// (standing in for a full disk or a failed lock); every call after that succeeds.
    private final class FailingOnceFacts: FactStoreWriting, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        static let detail = "simulated: could not lock the fact store"

        func recordTyped(
            sessionID: String, repoPath: String?, turnID: String, message: String, at: Date
        ) -> FactStorePass.PassResult {
            FactStorePass.PassResult()
        }

        func recordDispatched(
            sessionID: String, repoPath: String?, turnID: String, digest: Digest, at: Date
        ) -> FactStorePass.PassResult {
            lock.lock(); calls += 1; let isFirst = calls == 1; lock.unlock()
            return isFirst ? FactStorePass.PassResult(opOutcomes: [], storeFailure: Self.detail) : FactStorePass.PassResult()
        }

        func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
            forwardJobToRecordMethods(job, completion: completion)
        }
    }

    /// Without a ledger row to "retain", the equivalent guarantee is simpler and falls straight out of the
    /// design: a write that fails never stamps `factsRecordedAt`, so the card is exactly as unconfirmed as
    /// one that was never attempted at all, and the NEXT launch's `reconstructUnrecordedFacts` retries it the
    /// same way — with no separate "retained row" concept needed. This mirrors the deleted ledger's Finding 2
    /// (a failed write must not lose its only recovery record) while surfacing the failure through
    /// `storeErrors` exactly as before.
    @Test("a fact-store write that fails leaves factsRecordedAt unset, surfaces the failure, and is retried at the next launch")
    func failedWriteLeavesCardUnconfirmedAndIsRetriedNextLaunch() async throws {
        let workDir = Self.tempDirectory("failed-write")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let failing = FailingOnceFacts()
        let launch1Tracker = DispatchTracker()
        let sessionID = "s-failed-write"
        let promptID = "prompt-failed-write-1"

        let launch1 = OutcomeCoordinator(
            tracker: launch1Tracker,
            store: CanvasStore(directory: cardsDir),
            extractor: { _ in .success(Self.digest(summary: "did the thing")) },
            facts: failing
        )

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            launch1.factWorkDidFinish = { _ in continuation.resume() }
            do {
                try correlateDispatchedTurnFireAndForget(
                    coordinator: launch1, tracker: launch1Tracker, workDir: workDir, sessionID: sessionID, promptID: promptID
                )
            } catch {
                continuation.resume(throwing: error)
            }
        }

        #expect(
            launch1.storeErrors.contains { $0.contains(FailingOnceFacts.detail) },
            "expected the store failure to be surfaced on storeErrors, not swallowed -- got \(launch1.storeErrors)"
        )

        let midFlight = try CanvasStore(directory: cardsDir).load(sessionID: sessionID)
        #expect(
            midFlight.first?.factsRecordedAt == nil,
            "a failed write must leave factsRecordedAt unset -- otherwise the next launch would never retry it"
        )

        let recordingFacts = RecordingFacts()
        let launch2 = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: recordingFacts
        )
        launch2.loadFromDisk()
        launch2.drainFactWork()

        #expect(
            recordingFacts.dispatchedTurnIDs.contains("\(sessionID)#\(promptID)"),
            "expected the unconfirmed card to be retried at the next launch"
        )
    }

    // MARK: - The critical regression: reconstruction must not double-apply metadata ops

    /// Wraps a real `FactStorePass` and, on its FIRST `recordDispatched` call, signals `committed`
    /// immediately after delegating to the real pass (so the metadata-op mutation this call carries has
    /// already landed durably on disk) and then blocks on `release` before returning — letting a test observe
    /// the exact moment a card can be left mid-flight: the underlying write has genuinely committed, but
    /// `OutcomeCoordinator` has not yet had the chance to stamp `factsRecordedAt` on the card (that stamp
    /// only happens once this call RETURNS — see `scheduleFactRecording`).
    private final class PausingFacts: FactStoreWriting, @unchecked Sendable {
        let real: FactStorePass
        let committed = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var pausedOnce = false

        init(real: FactStorePass) { self.real = real }

        func recordDispatched(
            sessionID: String, repoPath: String?, turnID: String, digest: Digest, at: Date
        ) -> FactStorePass.PassResult {
            let result = real.recordDispatched(
                sessionID: sessionID, repoPath: repoPath, turnID: turnID, digest: digest, at: at
            )
            lock.lock()
            let shouldPause = !pausedOnce
            pausedOnce = true
            lock.unlock()
            if shouldPause {
                committed.signal()
                release.wait()
            }
            return result
        }

        func recordTyped(
            sessionID: String, repoPath: String?, turnID: String, message: String, at: Date
        ) -> FactStorePass.PassResult {
            real.recordTyped(sessionID: sessionID, repoPath: repoPath, turnID: turnID, message: message, at: at)
        }

        func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
            forwardJobToRecordMethods(job, completion: completion)
        }
    }

    /// Correlates one real dispatched turn (a socket-injected peer message carrying `dispatch.token`,
    /// matching `FactStorePassTests`'s own dispatched-path fixture) and waits for it to resolve `.ready`.
    @discardableResult
    private func correlateDispatchedTurn(
        coordinator: OutcomeCoordinator, tracker: DispatchTracker, workDir: URL, sessionID: String, promptID: String,
        boardID: UUID? = nil
    ) async throws -> OutcomeCard {
        let transcript = workDir.appendingPathComponent("\(sessionID).jsonl")
        let token = Dispatcher.newToken()
        let brief = "add a rate limiter"
        let record: [String: Any] = [
            "type": "user", "promptId": promptID,
            "promptSource": "system", "origin": ["kind": "peer", "from": "unknown"],
            "uuid": "root-uuid-\(promptID)",
            "message": ["role": "user",
                        "content": "Another Claude session sent a message:\n"
                                 + brief + Dispatcher.trailer(token: token)],
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: transcript, options: .atomic)

        // Seeds the SAME tracker `coordinator` was constructed with — `coordinator.handle` below correlates
        // through its own internal reference to this tracker, so `.record` has to land on that exact instance
        // or `begin`/`onResolved` never fire and the continuation hangs forever.
        tracker.record(sessionID: sessionID, boardID: boardID, brief: brief, token: token, transcriptOffset: 0)

        let event = StopEvent(
            sessionID: sessionID, cwd: workDir.path, transcriptPath: transcript.path,
            promptID: promptID, receivedAt: Date(), transcriptEndOffset: nil, lastAssistantMessage: nil
        )

        return await withCheckedContinuation { (continuation: CheckedContinuation<OutcomeCard, Never>) in
            coordinator.onResolved = { card in continuation.resume(returning: card) }
            coordinator.handle(event, promptIDForToken: { path, tok, offset in
                TranscriptScanner.promptID(inTranscriptAt: path, matchingToken: tok, after: offset)
            })
        }
    }

    /// Same correlation as above, but for a caller (the failed-write test) that does not need to observe the
    /// resolved card itself — only that `handle` was actually invoked, so its own `factWorkDidFinish`
    /// continuation is what it waits on instead.
    private func correlateDispatchedTurnFireAndForget(
        coordinator: OutcomeCoordinator, tracker: DispatchTracker, workDir: URL, sessionID: String, promptID: String
    ) throws {
        let transcript = workDir.appendingPathComponent("\(sessionID).jsonl")
        let token = Dispatcher.newToken()
        let brief = "add a rate limiter"
        let record: [String: Any] = [
            "type": "user", "promptId": promptID,
            "promptSource": "system", "origin": ["kind": "peer", "from": "unknown"],
            "uuid": "root-uuid-\(promptID)",
            "message": ["role": "user",
                        "content": "Another Claude session sent a message:\n"
                                 + brief + Dispatcher.trailer(token: token)],
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: transcript, options: .atomic)
        tracker.record(sessionID: sessionID, brief: brief, token: token, transcriptOffset: 0)

        let event = StopEvent(
            sessionID: sessionID, cwd: workDir.path, transcriptPath: transcript.path,
            promptID: promptID, receivedAt: Date(), transcriptEndOffset: nil, lastAssistantMessage: nil
        )
        coordinator.handle(event, promptIDForToken: { path, tok, offset in
            TranscriptScanner.promptID(inTranscriptAt: path, matchingToken: tok, after: offset)
        })
    }

    /// Drives the real `FactStorePass`/`FactStore`/`MetadataCache` trio (never a stub) so the metadata-op
    /// application this test cares about is the genuine article, paused via `PausingFacts` at the exact
    /// instant the op has committed but BEFORE `OutcomeCoordinator` gets to stamp `factsRecordedAt` on the
    /// card, then replayed through a second, independent `OutcomeCoordinator`/`FactStorePass` pointed at the
    /// same on-disk store — standing in for the next launch.
    @Test("reconstructing a card whose metadata op already committed does not re-apply it")
    func reconstructionDoesNotDoubleApplyMetadataOps() async throws {
        let workDir = Self.tempDirectory("reconstruct-idempotent")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let cache = MetadataCache(directory: cacheDir)
        let repoPath = workDir.path

        // Seeded so the op is judged (and applied) immediately by `MetadataOpApplier`, rather than deferred
        // because `metadataOrigin` is still `.pending` -- mirrors `FactStorePassTests.runGarbageOpsCase`'s
        // own setup.
        try cache.store(
            MetadataBlock(productIntent: "seeded so the op applies immediately, not deferred"),
            forRepoPath: repoPath
        )

        let realPass = FactStorePass(store: FactStore(directory: factsDir), cache: cache)
        let pausing = PausingFacts(real: realPass)

        let sessionID = "s-idempotent"
        let promptID = "prompt-idempotent-1"
        let addOp = MetadataOp(kind: .add, field: "invariants", text: "must stay true", source: "README.md")
        let launch1Tracker = DispatchTracker()

        let launch1 = OutcomeCoordinator(
            tracker: launch1Tracker,
            store: CanvasStore(directory: cardsDir),
            extractor: { _ in .success(Self.digest(summary: "did the thing", metadataOps: [addOp])) },
            facts: pausing
        )

        try await correlateDispatchedTurn(
            coordinator: launch1, tracker: launch1Tracker, workDir: workDir,
            sessionID: sessionID, promptID: promptID
        )

        // `correlateDispatchedTurn` returns as soon as the CARD resolves `.ready` -- which happens BEFORE
        // `scheduleDispatchedRecord` even runs.
        #expect(blockingWait(pausing.committed, timeout: 10), "precondition: the real write never committed")

        let midFlightDoc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(midFlightDoc.metadata.invariants.count == 1, "precondition: the op committed exactly once before the simulated crash")

        let midFlightCard = try CanvasStore(directory: cardsDir).load(sessionID: sessionID)
        #expect(
            midFlightCard.first?.factsRecordedAt == nil,
            "precondition: the card must still be unconfirmed at the moment of the simulated crash"
        )

        // launch1 is now abandoned mid-flight (its `factQueue` thread is parked on `pausing.release`) --
        // exactly how a real process would be gone after a crash in this same spot. launch2 stands in for the
        // next Canvas launch: a FRESH `OutcomeCoordinator`/ `FactStorePass` over the SAME on-disk
        // cards/facts/cache directories, reconstructing from the card alone.
        let launch2 = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: FactStorePass(store: FactStore(directory: factsDir), cache: cache)
        )
        // See `unconfirmedReadyCardIsReconstructedAtNextLaunch`'s own comment on why `drainFactWork` alone is
        // not enough to observe `factsRecordedAt` having been stamped -- that stamp is a separate main-actor
        // hop off `factQueue`.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            launch2.factWorkDidFinish = { _ in continuation.resume() }
            launch2.loadFromDisk()
        }
        launch2.drainFactWork()

        let finalDoc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(
            finalDoc.metadata.invariants.count == 1,
            "expected exactly one invariants entry after reconstruction, found \(finalDoc.metadata.invariants.count) -- the replayed write must not re-apply an already-committed metadata op"
        )
        #expect(
            finalDoc.summaries.contains { $0.turnID == "\(sessionID)#\(promptID)" },
            "the turn's summary must still be present after reconstruction"
        )

        let finalCard = try CanvasStore(directory: cardsDir).load(sessionID: sessionID)
        #expect(finalCard.first?.factsRecordedAt != nil, "the reconstructed card must be stamped confirmed after success")

        // Cleanup: let launch1's parked thread finish so nothing leaks past this test, and so `workDir` is
        // not removed out from under it.
        pausing.release.signal()
        launch1.drainFactWork()
    }

    // MARK: - Concurrent reconstruction of the same card does not double-apply either

    /// A `FactStoreWriting` stub whose calls always succeed, immediately.
    private final class ImmediateFacts: FactStoreWriting, @unchecked Sendable {
        let real: FactStorePass
        init(real: FactStorePass) { self.real = real }
        func recordTyped(
            sessionID: String, repoPath: String?, turnID: String, message: String, at: Date
        ) -> FactStorePass.PassResult {
            real.recordTyped(sessionID: sessionID, repoPath: repoPath, turnID: turnID, message: message, at: at)
        }
        func recordDispatched(
            sessionID: String, repoPath: String?, turnID: String, digest: Digest, at: Date
        ) -> FactStorePass.PassResult {
            real.recordDispatched(sessionID: sessionID, repoPath: repoPath, turnID: turnID, digest: digest, at: at)
        }

        func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
            forwardJobToRecordMethods(job, completion: completion)
        }
    }

    /// The deleted ledger's Finding 5 was about two `OutcomeCoordinator` instances racing the SAME ledger
    /// file. There is no ledger file any more, but the analogous risk still deserves a check: two instances
    /// reconstructing the SAME unconfirmed card concurrently must not double-apply its metadata op between
    /// them.
    @Test("two OutcomeCoordinator instances reconstructing the same unconfirmed card concurrently do not double-apply its metadata op")
    func concurrentReconstructionDoesNotDoubleApply() throws {
        let workDir = Self.tempDirectory("reconstruct-concurrency")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let factsDir = workDir.appendingPathComponent("facts")
        let cacheDir = workDir.appendingPathComponent("cache")
        let cache = MetadataCache(directory: cacheDir)
        let repoPath = workDir.path
        let sessionID = "s-concurrent-reconstruct"

        try cache.store(MetadataBlock(productIntent: "seeded"), forRepoPath: repoPath)

        let addOp = MetadataOp(kind: .add, field: "invariants", text: "must stay true", source: "README.md")
        let store = CanvasStore(directory: cardsDir)
        try seedReadyCard(
            in: store, sessionID: sessionID, repoPath: repoPath,
            summary: "concurrent reconstruction target", metadataOps: [addOp]
        )

        let racerCount = 6
        let racers = (0..<racerCount).map { _ in
            OutcomeCoordinator(
                tracker: DispatchTracker(),
                store: CanvasStore(directory: cardsDir),
                extractor: { _ in .failure(.binaryNotFound) },
                facts: ImmediateFacts(real: FactStorePass(store: FactStore(directory: factsDir), cache: cache))
            )
        }
        for racer in racers { racer.loadFromDisk() }
        for racer in racers { racer.drainFactWork() }

        let finalDoc = try FactStore(directory: factsDir).load(sessionID: sessionID)
        #expect(
            finalDoc.metadata.invariants.count == 1,
            "expected exactly one invariants entry after \(racerCount) concurrent reconstructions, found \(finalDoc.metadata.invariants.count)"
        )
    }

    // MARK: - The known gap: a typed turn's write has no card to reconstruct from

    /// A `FactStoreWriting` stub whose `recordTyped` blocks for a fixed delay before returning — standing in
    /// for a write still queued (or still merely running) at the moment Canvas quits.
    private final class SlowFacts: FactStoreWriting, @unchecked Sendable {
        let delay: TimeInterval
        init(delay: TimeInterval) { self.delay = delay }

        func recordDispatched(
            sessionID: String, repoPath: String?, turnID: String, digest: Digest, at: Date
        ) -> FactStorePass.PassResult {
            Thread.sleep(forTimeInterval: delay)
            return FactStorePass.PassResult()
        }

        func recordTyped(
            sessionID: String, repoPath: String?, turnID: String, message: String, at: Date
        ) -> FactStorePass.PassResult {
            Thread.sleep(forTimeInterval: delay)
            return FactStorePass.PassResult()
        }

        func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
            forwardJobToRecordMethods(job, completion: completion)
        }
    }

    /// Delivers one real typed Stop event through the watcher and `coordinator.handle`, mirroring exactly how
    /// a real typed turn schedules its fact-store write in production.
    private func scheduleTypedWrite(
        coordinator: OutcomeCoordinator, workDir: URL, sessionID: String, promptID: String
    ) throws {
        let eventsDir = workDir.appendingPathComponent("events-\(promptID)")
        try FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)
        let payload = StopEventSpoolTests.payload(sessionID, promptID: promptID, extra: "typed, unrecoverable write")

        var captured: [StopEvent] = []
        let watcher = StopEventWatcher(directory: eventsDir) { captured.append($0) }
        watcher.start()
        try StopEventSpoolTests.publish(payload, in: eventsDir)
        watcher.drain()

        guard let event = captured.first else {
            Issue.record("the watcher never delivered the published event")
            return
        }
        coordinator.handle(event, promptIDForToken: { _, _, _ in nil })
    }

    /// Documents, explicitly and as a passing test rather than a comment alone, the one durability gap this
    /// redesign accepts: a TYPED turn never correlates to a dispatch, so no `OutcomeCard` is ever built for
    /// it — there is nothing durable for `reconstructUnrecordedFacts` to reconstruct such a write FROM. See
    /// `OutcomeCoordinator`'s own top-level doc comment for why this trade was made deliberately.
    @Test("a typed turn's fact-store write, if never confirmed, is genuinely lost -- there is no card to reconstruct it from")
    func typedTurnWriteIsNotRecoverableAcrossLaunches() throws {
        let workDir = Self.tempDirectory("typed-unrecoverable")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards1")
        let slowFacts = SlowFacts(delay: 1.0)
        let sessionID = "s-typed-unrecoverable"
        let promptID = "prompt-typed-unrecoverable-1"

        let launch1 = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: slowFacts
        )

        try scheduleTypedWrite(coordinator: launch1, workDir: workDir, sessionID: sessionID, promptID: promptID)

        // No drain here -- this is the moment a process could exit having never confirmed the write, and
        // (unlike a dispatched turn) no card was ever created to reconstruct it from.

        let recordingFacts = RecordingFacts()
        let launch2 = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: workDir.appendingPathComponent("cards2")),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: recordingFacts
        )
        launch2.loadFromDisk()
        launch2.drainFactWork()

        #expect(
            recordingFacts.typedTurnIDs.isEmpty,
            "there is no mechanism by which a typed turn's write could be recovered -- this documents that gap, it does not test a bug"
        )
        #expect(
            (try? CanvasStore(directory: cardsDir).load(sessionID: sessionID))?.isEmpty ?? true,
            "precondition: a typed turn never creates a card at all, dispatched or otherwise"
        )

        // Let launch1's still-running slow write actually finish before the temp directory is removed out
        // from under it.
        launch1.drainFactWork()
    }

    // MARK: - The board on a job, and what stamps a card

    /// `factWorkDidFinish` is `@Sendable`, so a count it decrements has to be a reference it can capture.
    private final class Countdown: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        init(_ count: Int) { remaining = count }
        func tick() -> Bool {
            lock.lock(); defer { lock.unlock() }
            remaining -= 1
            return remaining == 0
        }
    }

    /// Completes every job with one fixed outcome, optionally later and from another thread, and writes
    /// nothing — so the only thing under test is what `OutcomeCoordinator` does with the outcome.
    private final class OutcomeFacts: FactStoreWriting, @unchecked Sendable {
        let outcome: JobRecordOutcome
        let asynchronously: Bool
        init(_ outcome: JobRecordOutcome, asynchronously: Bool = false) {
            self.outcome = outcome
            self.asynchronously = asynchronously
        }
        func recordDispatched(
            sessionID: String, repoPath: String?, turnID: String, digest: Digest, at: Date
        ) -> FactStorePass.PassResult {
            Issue.record("the coordinator must call recordJobFinished, not recordDispatched")
            return FactStorePass.PassResult()
        }
        func recordTyped(
            sessionID: String, repoPath: String?, turnID: String, message: String, at: Date
        ) -> FactStorePass.PassResult {
            Issue.record("the coordinator must call recordJobFinished, not recordTyped")
            return FactStorePass.PassResult()
        }
        func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
            let outcome = self.outcome
            if asynchronously {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { completion(outcome) }
            } else {
                completion(outcome)
            }
        }
    }

    @Test("a correlated dispatch from a board persists that board on its card")
    func correlatedCardPersistsBoardID() async throws {
        let workDir = Self.tempDirectory("board-on-card")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let tracker = DispatchTracker()
        let coordinator = OutcomeCoordinator(
            tracker: tracker, store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) }
        )
        let board = UUID()
        let resolved = try await correlateDispatchedTurn(
            coordinator: coordinator, tracker: tracker, workDir: workDir,
            sessionID: "s-board-card", promptID: "prompt-board-card", boardID: board
        )

        #expect(resolved.boardID == board)
        let persisted = try CanvasStore(directory: cardsDir).load(sessionID: "s-board-card")
        #expect(persisted.first?.boardID == board, "the launch replay reads the persisted card, so the board has to be on it")
    }

    @Test("a replayed card reaches the writer as a dispatch job carrying its board, turn id and brief")
    func replayedCardForwardsItsBoardID() async throws {
        let workDir = Self.tempDirectory("replay-board")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let board = UUID()
        let seeded = try seedReadyCard(
            in: CanvasStore(directory: cardsDir), sessionID: "s-replay-board", repoPath: workDir.path,
            summary: "replayed with a board", boardID: board
        )
        let unboarded = try seedReadyCard(
            in: CanvasStore(directory: cardsDir), sessionID: "s-replay-noboard", repoPath: workDir.path,
            summary: "replayed without a board"
        )

        let recording = RecordingFacts()
        let launch = OutcomeCoordinator(
            tracker: DispatchTracker(), store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) }, facts: recording
        )
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let remaining = Countdown(2)
            launch.factWorkDidFinish = { _ in
                if remaining.tick() { continuation.resume() }
            }
            launch.loadFromDisk()
        }

        let job = try #require(recording.jobs.first { $0.sessionID == "s-replay-board" })
        #expect(job.boardID == board)
        #expect(job.kind == .dispatch)
        #expect(job.jobID == TurnIdentity.id(for: seeded.window, sessionID: "s-replay-board"))
        #expect(job.brief == seeded.briefExcerpt)
        #expect(job.repoPath == workDir.path)
        #expect(job.finishedAt == seeded.resolvedAt)
        #expect(job.content == .dispatch(Self.digest(summary: "replayed with a board"), seeded.window))

        let plain = try #require(recording.jobs.first { $0.sessionID == "s-replay-noboard" },
                                 "a card with no board is still forwarded while FactStorePass is the writer")
        #expect(plain.boardID == nil)
        #expect(recording.dispatchedTurnIDs.contains(TurnIdentity.id(for: unboarded.window, sessionID: "s-replay-noboard")))
    }

    /// Only `.saved` and `.skipped` mean a card is done with.
    @Test("factsRecordedAt is stamped on .saved and .skipped, and not on .failed, .truncated or .refused",
          arguments: [
            (JobRecordOutcome.saved, true), (.skipped("setting off"), true),
            (.failed("disk full"), false), (.truncated, false), (.refused, false),
          ])
    func stampFollowsTheOutcome(outcome: JobRecordOutcome, stamps: Bool) async throws {
        let workDir = Self.tempDirectory("stamp")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let seeded = try seedReadyCard(
            in: CanvasStore(directory: cardsDir), sessionID: "s-stamp", repoPath: workDir.path, summary: "stamp?"
        )
        let launch = OutcomeCoordinator(
            tracker: DispatchTracker(), store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) }, facts: OutcomeFacts(outcome, asynchronously: true)
        )
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            launch.factWorkDidFinish = { _ in continuation.resume() }
            launch.loadFromDisk()
        }

        let reloaded = try CanvasStore(directory: cardsDir).load(sessionID: "s-stamp")
        let card = try #require(reloaded.first { $0.id == seeded.id })
        #expect((card.factsRecordedAt != nil) == stamps, "outcome \(outcome)")
        if case let .failed(detail) = outcome {
            #expect(launch.storeErrors.contains { $0.contains(detail) }, "a failed write is still surfaced: \(launch.storeErrors)")
        }
    }

    @Test("a typed turn reaches the writer with the board the resolver names, and without one when it names none")
    func typedTurnCarriesTheResolvedBoard() async throws {
        let workDir = Self.tempDirectory("typed-board")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let board = UUID()
        let recording = RecordingFacts()
        let coordinator = OutcomeCoordinator(
            tracker: DispatchTracker(), store: CanvasStore(directory: workDir.appendingPathComponent("cards")),
            extractor: { _ in .failure(.binaryNotFound) }, facts: recording,
            boardIDForSession: { $0 == "s-typed-board" ? board : nil }
        )
        let onBoard = StopEvent(sessionID: "s-typed-board", cwd: "/repo", transcriptPath: "/tmp/none.jsonl",
                                promptID: "p-typed-1", receivedAt: Date(timeIntervalSince1970: 1_700_000_500),
                                lastAssistantMessage: "done on the board")
        let offBoard = StopEvent(sessionID: "s-typed-loose", cwd: "/repo", transcriptPath: "/tmp/none.jsonl",
                                 promptID: "p-typed-2", receivedAt: Date(), lastAssistantMessage: "done alone")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let remaining = Countdown(2)
            coordinator.factWorkDidFinish = { _ in
                if remaining.tick() { continuation.resume() }
            }
            coordinator.handle(onBoard, promptIDForToken: { _, _, _ in nil })
            coordinator.handle(offBoard, promptIDForToken: { _, _, _ in nil })
        }

        let job = try #require(recording.jobs.first { $0.sessionID == "s-typed-board" })
        #expect(job.boardID == board)
        #expect(job.kind == .typed)
        #expect(job.jobID == TurnIdentity.id(for: onBoard))
        #expect(job.content == .typed(message: "done on the board"))
        #expect(job.repoPath == "/repo")
        #expect(job.finishedAt == onBoard.receivedAt)

        let loose = try #require(recording.jobs.first { $0.sessionID == "s-typed-loose" })
        #expect(loose.boardID == nil)
        #expect(recording.typedTurnIDs.sorted() == [TurnIdentity.id(for: onBoard), TurnIdentity.id(for: offBoard)].sorted(),
                "both still reach FactStorePass's typed tier exactly as before")
    }

    // MARK: -: a manager run lost to a quit is replayed

    /// Holds a memory manager call until `open`, so a run can be "still out" when a launch ends.
    private final class HeldTransport: @unchecked Sendable, ModelCalling {
        private let lock = NSLock()
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func open() {
            lock.lock()
            isOpen = true
            let resumed = waiting
            waiting = []
            lock.unlock()
            resumed.forEach { $0.resume() }
        }

        private func park(_ continuation: CheckedContinuation<Void, Never>) {
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiting.append(continuation)
                lock.unlock()
            }
        }

        func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
            await withCheckedContinuation { park($0) }
            return .success(ModelReply(text: "<disk>Replayed disk.</disk>", stopReason: "end_turn"))
        }
    }

    /// Answers every call with a valid memory at once.
    private struct ReplayedDisk: ModelCalling {
        func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
            .success(ModelReply(text: "<disk>Replayed disk.</disk>", stopReason: "end_turn"))
        }
    }

    private nonisolated static func pass(store: FactStore, transport: any ModelCalling)
        -> WorkingMemoryPass {
        WorkingMemoryPass(
            fallback: FactStorePass(store: store), store: store,
            config: { WorkingMemoryConfig() },
            route: { _ in MemoryRoute(credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"), model: nil) },
            project: { _ in "" }, transcriptPath: { _, _ in nil },
            transport: transport, trace: { _ in }
        )
    }

    @Test("a dispatch whose memory manager run was still out at quit stays unrecorded, and the next launch replays and saves it")
    func unfinishedManagerRunIsReplayed() async throws {
        let workDir = Self.tempDirectory("wm-replay")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let facts = FactStore(directory: workDir.appendingPathComponent("facts"))
        let board = UUID()
        let seeded = try seedReadyCard(in: CanvasStore(directory: cardsDir), sessionID: "s-wm-replay",
                                       repoPath: workDir.path, summary: "replay me", boardID: board)

        // Launch 1: the run is still out when the app quits.
        let held = HeldTransport()
        let launch1 = OutcomeCoordinator(
            tracker: DispatchTracker(), store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: Self.pass(store: facts, transport: held)
        )
        launch1.loadFromDisk()
        #expect(launch1.drainFactWork(timeout: 0.2) == false, "the queue is empty but the manager run is still out")
        let afterQuit = try CanvasStore(directory: cardsDir).load(sessionID: "s-wm-replay")
        #expect(afterQuit.first { $0.id == seeded.id }?.factsRecordedAt == nil)
        #expect(try facts.load(boardID: board) == nil)

        // Launch 2: the same card is replayed, the run finishes, the card is stamped.
        let launch2 = OutcomeCoordinator(
            tracker: DispatchTracker(), store: CanvasStore(directory: cardsDir),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: Self.pass(store: facts, transport: ReplayedDisk())
        )
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            launch2.factWorkDidFinish = { _ in continuation.resume() }
            launch2.loadFromDisk()
        }
        #expect(try facts.load(boardID: board)?.disk == "Replayed disk.")
        #expect(try facts.load(boardID: board)?.version == 1)
        let reloaded = try CanvasStore(directory: cardsDir).load(sessionID: "s-wm-replay")
        #expect(reloaded.first { $0.id == seeded.id }?.factsRecordedAt != nil)

        held.open()
    }
}

// MARK: - A job the working memory already folded in is not folded in again

extension OutcomeCoordinatorPendingFactsReplayTests {

    /// Counts memory manager calls and answers each with a valid memory.
    private final class CountingMemoryTransport: @unchecked Sendable, ModelCalling {
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        private func count() { lock.lock(); _calls += 1; lock.unlock() }

        func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
            count()
            return .success(ModelReply(
                text: "<disk>A voice app.</disk>\n<entry id=\"e\" source=\"dispatch\">Done.</entry>\n<reasons>r</reasons>",
                stopReason: "end_turn", inputTokens: 1, outputTokens: 1))
        }
    }

    private func loadAndWait(_ coordinator: OutcomeCoordinator) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            coordinator.factWorkDidFinish = { _ in continuation.resume() }
            coordinator.loadFromDisk()
        }
        coordinator.drainFactWork()
    }

    /// The quit case: a launch folds a card into the board's memory and saves, but quits before the card's
    /// `factsRecordedAt` stamp lands.
    @Test("a card saved into the working memory but not stamped before quit is not folded in again at the next launch")
    func savedButUnstampedCardIsNotFoldedTwice() async throws {
        let workDir = Self.tempDirectory("wm-replay")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cardsDir = workDir.appendingPathComponent("cards")
        let factStore = FactStore(directory: workDir.appendingPathComponent("facts"))
        let board = UUID()
        let sessionID = "s-wm-replay"
        let seeded = try seedReadyCard(in: CanvasStore(directory: cardsDir), sessionID: sessionID,
                                       repoPath: workDir.path, summary: "wm replay", boardID: board)
        let transport = CountingMemoryTransport()

        func launch() -> (OutcomeCoordinator, WorkingMemoryPass) {
            let pass = WorkingMemoryPass(
                fallback: RecordingFacts(), store: factStore,
                config: { WorkingMemoryConfig() },
                route: { _ in MemoryRoute(credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"), model: nil) },
                project: { _ in "" },
                transcriptPath: { _, _ in nil },
                transport: transport,
                trace: { _ in }
            )
            let coordinator = OutcomeCoordinator(
                tracker: DispatchTracker(), store: CanvasStore(directory: cardsDir),
                extractor: { _ in .failure(.binaryNotFound) }, facts: pass
            )
            return (coordinator, pass)
        }

        let (launch1, pass1) = launch()
        await loadAndWait(launch1)
        #expect(pass1.drain(timeout: 10))
        #expect(transport.calls == 1)
        let turnID = TurnIdentity.id(for: seeded.window, sessionID: sessionID)
        #expect(try factStore.load(boardID: board)?.recordedJobIDs == [turnID])

        // The stamp is lost: the card is back on disk unrecorded.
        try CanvasStore(directory: cardsDir).upsert(seeded)

        let (launch2, pass2) = launch()
        await loadAndWait(launch2)
        #expect(pass2.drain(timeout: 10))
        #expect(transport.calls == 1, "the replayed job must not reach the memory manager again")
        #expect(try factStore.load(boardID: board)?.version == 1)
        let reloaded = try CanvasStore(directory: cardsDir).load(sessionID: sessionID)
        #expect(reloaded.first { $0.id == seeded.id }?.factsRecordedAt != nil)
    }
}
