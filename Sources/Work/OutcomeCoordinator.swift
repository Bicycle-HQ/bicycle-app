import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

/// Owns the outcome-card lifecycle: correlate a Stop event, persist an `.extracting` card, extract off the main actor, resolve.
/// A `.ready` card is persisted before its fact write, and `loadFromDisk()` replays unconfirmed ones; a typed turn's write is lost if Canvas quits first.
@MainActor
@Observable
public final class OutcomeCoordinator {

    /// Runs on a background queue: an extraction can block for up to `DigestExtractor.Options.timeout`.
    public typealias Extractor = @Sendable (TurnWindow) -> Result<Digest, ExtractionFailure>

    /// Newest first. `begin`/`finish`/`retry` update this and persist before returning.
    public private(set) var cards: [String: [OutcomeCard]] = [:]

    /// Shown by `OutcomeCardList` as a warning row.
    public private(set) var storeErrors: [String] = []

    /// A broken fact store fails on every turn, so the visible list is bounded too.
    static let maxStoreErrors = 50

    /// Across all sessions: retention bounds each file, this bounds the work.
    static let maxReplayPerLaunch = 500

    private var storeErrorPositions: [String: Int] = [:]
    private var storeErrorRepeats: [String: Int] = [:]
    private var suppressedStoreErrors = 0

    /// Repeats of a `key` replace that key's line, so a recurring condition stays one current line.
    func recordStoreError(_ message: String, key: String? = nil) {
        let key = key ?? message
        if let position = storeErrorPositions[key] {
            let repeats = (storeErrorRepeats[key] ?? 1) + 1
            storeErrorRepeats[key] = repeats
            storeErrors[position] = "\(message) (reported \(repeats)×)"
            return
        }
        guard storeErrors.count < Self.maxStoreErrors else {
            suppressedStoreErrors += 1
            let summary = "\(suppressedStoreErrors) further persistence failure(s) not shown"
            if let position = storeErrorPositions["__overflow__"] {
                storeErrors[position] = summary
            } else {
                storeErrorPositions["__overflow__"] = storeErrors.count
                storeErrors.append(summary)
            }
            return
        }
        storeErrorPositions[key] = storeErrors.count
        storeErrorRepeats[key] = 1
        storeErrors.append(message)
    }

    private var running = 0
    private var waiting: [UUID] = []

    /// Process-wide: the bound is on total concurrent `claude -p` subprocesses (8 GB machines).
    public static let maxConcurrentExtractions = 2

    /// Fires once per correlation, so `AppModel` writes one Activity line per dispatch.
    public var onCorrelated: ((PendingDispatch, StopEvent, OutcomeCard) -> Void)?

    /// Fires exactly once per card, when it reaches a terminal state.
    public var onResolved: ((OutcomeCard) -> Void)?

    /// Emits `dispatch→stop <n>s` at correlation and `stop→digest <n>s` at resolution.
    public var trace: (@Sendable (String) -> Void)?

    private let tracker: DispatchTracker
    private let store: OutcomeStore
    /// The tracker cannot record this: the card id is minted in `begin`.
    public var dispatchLedger: DispatchLedger?

    /// Records the agent's reply as a conversation turn. `nil` is fine: the dispatch still cards and speaks.
    public var conversationLedger: (any ConversationLedger)?

    /// Conversation turns are read back on every resume, so a long reply would crowd out earlier turns.
    public static let maxRecordedReplyCharacters = 2_000

    private let extractor: Extractor

    /// `nonisolated` so `drainFactWork(timeout:)` can check `FactStoreDraining` off the main actor.
    private nonisolated let facts: FactStoreWriting?

    /// Typed turns name only a session; boards live in `SessionManager`, which supplies this.
    private let boardIDForSession: @MainActor (String) -> UUID?

    /// Serial so `drainFactWork()` has one barrier point.
    /// `nonisolated` so termination can wait on it without hopping to the main actor.
    private nonisolated let factQueue = DispatchQueue(label: "canvas.facts", qos: .utility)

    /// For tests and diagnostics only.
    public var factWorkDidFinish: (@Sendable (String) -> Void)?

    /// Must be `.concurrent`: a serial queue caps extractions at one. `pump()`'s `running` counter is the real bound.
    /// A `DispatchQueue`, not `Task.detached`: a run blocks a thread for minutes.
    private let digestQueue = DispatchQueue(label: "canvas.digest", qos: .utility, attributes: .concurrent)

    public init(
        tracker: DispatchTracker,
        store: OutcomeStore = CanvasStore(),
        extractor: @escaping Extractor = { DigestExtractor.extract(window: $0) },
        facts: FactStoreWriting? = nil,
        boardIDForSession: @escaping @MainActor (String) -> UUID? = { _ in nil }
    ) {
        self.tracker = tracker
        self.store = store
        self.extractor = extractor
        self.facts = facts
        self.boardIDForSession = boardIDForSession
    }

    // MARK: - Correlation entry points

    /// Re-attempts every unmatched event too, so an earlier sibling is picked up on the same tick.
    public func handle(_ event: StopEvent, promptIDForToken: (String, String, UInt64) -> String?) {
        if let correlation = tracker.offer(event, promptIDForToken: promptIDForToken) {
            begin(dispatch: correlation.dispatch, event: correlation.event,
                  sessionName: sessionName(for: correlation.event.sessionID))
        }
        retryUnmatched(promptIDForToken: promptIDForToken)
        scheduleTypedRecord(for: event)
    }

    /// No card backs a typed turn, so a write still queued at quit is lost (see the class doc).
    /// A session with no board still forwards with `boardID == nil`.
    private func scheduleTypedRecord(for event: StopEvent) {
        guard let facts, let message = event.lastAssistantMessage else { return }
        let sessionID = event.sessionID
        let turnID = TurnIdentity.id(for: event)
        let job = BackgroundJobResult(
            boardID: boardIDForSession(sessionID),
            jobID: turnID,
            brief: "",
            sessionID: sessionID,
            repoPath: event.cwd,
            finishedAt: event.receivedAt,
            content: .typed(message: message)
        )
        factQueue.async { [weak self] in
            facts.recordJobFinished(job) { [weak self] outcome in
                // A typed turn has no card to stamp; `.skipped` is a deliberate non-write.
                if let detail = Self.failureDetail(outcome) {
                    self?.recordStoreFailure(detail, kind: .typed, sessionID: sessionID, turnID: turnID)
                }
                self?.notifyFactWorkDidFinish("typed")
            }
        }
    }

    /// `nonisolated` so a writer's completion can call it from any thread.
    nonisolated private static func failureDetail(_ outcome: JobRecordOutcome) -> String? {
        switch outcome {
        case .saved, .skipped: nil
        case let .failed(detail): detail
        case .truncated: "the memory update was cut off at the output limit"
        case .refused: "the provider refused the memory update"
        }
    }

    nonisolated private func notifyFactWorkDidFinish(_ label: String) {
        Task { @MainActor in
            self.factWorkDidFinish?(label)
        }
    }

    /// Lets `AppModel`'s 3s poll timer retry the unmatched backlog without a Stop event.
    public func retryUnmatched(promptIDForToken: (String, String, UInt64) -> String?) {
        for correlation in tracker.retryUnmatched(promptIDForToken: promptIDForToken) {
            begin(dispatch: correlation.dispatch, event: correlation.event,
                  sessionName: sessionName(for: correlation.event.sessionID))
        }
    }

    /// Completion for an agent with no Stop event or readable transcript (codex exec); the caller built the digest.
    /// The card is born terminal, and its `TurnWindow` names no file with `startOffset == endOffset`, so retry is impossible.
    /// A token with no pending dispatch is ignored: it was cancelled, and a card would resurrect it.
    public func completeSynthetically(sessionID: String, token: String, cwd: String,
                                      sessionName: String, reply: String, digest: Digest,
                                      finishedAt: Date) {
        guard let dispatch = tracker.take(sessionID: sessionID, token: token) else { return }

        let window = TurnWindow(transcriptPath: "", startOffset: 0, endOffset: 0,
                                rootUUID: "", promptID: token)
        var card = OutcomeCard(
            sessionID: sessionID,
            repoPath: cwd,
            sessionName: sessionName,
            briefExcerpt: dispatch.brief,
            window: window,
            dispatchedAt: dispatch.dispatchedAt,
            stoppedAt: finishedAt,
            resolvedAt: finishedAt,
            state: .ready(digest),
            boardID: dispatch.boardID
        )

        setCard(card)
        let persist = persistTerminal(card)
        card = persist.card
        setCard(card)

        // Before the correlation row: the transcript folds in ledger-id order.
        recordSyntheticReply(dispatch: dispatch, sessionID: sessionID, reply: reply)

        try? dispatchLedger?.recordCorrelated(dispatch.scope(sessionID: sessionID), token: token,
                                              cardID: card.id, promptID: token, window: window)

        // The card is already resolved, so both fire: started, then finished.
        let event = StopEvent(sessionID: sessionID, cwd: cwd, transcriptPath: "",
                              promptID: token, receivedAt: finishedAt,
                              lastAssistantMessage: reply.isEmpty ? nil : reply)
        onCorrelated?(dispatch, event, card)
        trace?(String(format: "dispatch→exit %.2fs (synthesised, no Stop event)", card.dispatchToStop))
        onResolved?(card)

        if !persist.persisted {
            recordStoreError(
                "\(sessionID): the completed card could not be saved, so this run's outcome will "
                + "not survive a relaunch",
                key: "unpersistedsynthetic:\(sessionID)"
            )
        }

        scheduleDispatchedRecord(card: card)
    }

    private func recordSyntheticReply(dispatch: PendingDispatch, sessionID: String, reply: String) {
        guard let conversationLedger else { return }
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try? conversationLedger.recordTurn(
            dispatch.scope(sessionID: sessionID),
            speaker: .agent,
            text: String(trimmed.prefix(Self.maxRecordedReplyCharacters))
        )
    }

    /// `AppModel` owns `AgentSession`s; fall back to a previous card's name, then an 8-character id prefix.
    private func sessionName(for sessionID: String) -> String {
        cards[sessionID]?.first?.sessionName
            ?? (sessionID.isEmpty ? "Session" : String(sessionID.prefix(8)))
    }

    // MARK: - Beginning a correlated dispatch

    /// Persists synchronously before returning, so the card is on disk at once.
    /// A store or window failure resolves the card `.failed` and enqueues nothing: an unrecorded card must not bill an extraction.
    private func begin(dispatch: PendingDispatch, event: StopEvent, sessionName: String) {
        let (window, located) = buildWindow(dispatch: dispatch, event: event)

        var card = OutcomeCard(
            sessionID: event.sessionID,
            repoPath: event.cwd,
            sessionName: sessionName,
            briefExcerpt: dispatch.brief,
            window: window,
            dispatchedAt: dispatch.dispatchedAt,
            stoppedAt: event.receivedAt,
            state: located
                ? .extracting
                : .failed(.sourceWindowLost(
                    path: event.transcriptPath,
                    detail: "Could not relocate this turn in the transcript at the moment Stop arrived."
                  )),
            // On the card so launch replay has the board too.
            boardID: dispatch.boardID
        )
        if !located { card.resolvedAt = Date() }

        setCard(card)
        card = persistNewCard(card)
        setCard(card)

        // Before the correlation row: the transcript folds in ledger-id order, and a later reply would read as after the dispatch closed.
        recordAgentReply(dispatch: dispatch, event: event)

        // Closing it stops a relaunch re-awaiting this brief. Best-effort.
        // Uses the dispatch's scope, not the event's session, so both halves land on the same board.
        try? dispatchLedger?.recordCorrelated(dispatch.scope(sessionID: event.sessionID), token: dispatch.token,
                                             cardID: card.id, promptID: event.promptID, window: window)

        if card.isTerminal {
            onResolved?(card)
            return
        }

        onCorrelated?(dispatch, event, card)
        trace?(String(format: "dispatch→stop %.2fs", card.dispatchToStop))
        waiting.append(card.id)
        pump()
    }

    /// Same scope as `recordCorrelated`. Recorded for terminal cards too. Best-effort.
    /// Ledger only: live history rehydrates from the ledger, so feeding it too would show the reply twice.
    private func recordAgentReply(dispatch: PendingDispatch, event: StopEvent) {
        guard let conversationLedger else { return }
        let reply = (event.lastAssistantMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { return }
        try? conversationLedger.recordTurn(
            dispatch.scope(sessionID: event.sessionID),
            speaker: .agent,
            text: String(reply.prefix(Self.maxRecordedReplyCharacters))
        )
    }

    /// Scans again: the tracker's correlation proved a `promptId`, not where the record starts.
    /// `endOffset` prefers the watcher's stamped boundary, stable against later appends.
    private func buildWindow(dispatch: PendingDispatch, event: StopEvent) -> (window: TurnWindow, located: Bool) {
        let location = TranscriptScanner.locateTurn(
            inTranscriptAt: event.transcriptPath,
            matchingToken: dispatch.token,
            after: dispatch.transcriptOffset
        )
        let startOffset = location?.recordOffset ?? dispatch.transcriptOffset
        let endOffset = event.transcriptEndOffset ?? Self.fileSize(atPath: event.transcriptPath) ?? startOffset

        let window = TurnWindow(
            transcriptPath: event.transcriptPath,
            startOffset: startOffset,
            endOffset: endOffset,
            rootUUID: location?.uuid ?? "",
            promptID: location?.promptID ?? event.promptID
        )
        return (window, location != nil)
    }

    private static func fileSize(atPath path: String) -> UInt64? {
        guard !path.isEmpty,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? UInt64
        else { return nil }
        return size
    }

    // MARK: - Running extractions

    /// Never holds the main actor during an extraction.
    private func pump() {
        while running < Self.maxConcurrentExtractions, !waiting.isEmpty {
            let cardID = waiting.removeFirst()
            guard let card = card(withID: cardID) else { continue }
            running += 1
            dispatchExtraction(cardID: cardID, sessionID: card.sessionID, window: card.window)
        }
    }

    private func dispatchExtraction(cardID: UUID, sessionID: String, window: TurnWindow) {
        let extractor = self.extractor
        let onComplete: @Sendable (Result<Digest, ExtractionFailure>) -> Void = { [weak self] result in
            Task { @MainActor in
                self?.finish(cardID: cardID, sessionID: sessionID, result: result)
            }
        }
        digestQueue.async {
            onComplete(extractor(window))
        }
    }

    /// A save failure does not revert the state: the extraction already ran and was billed.
    private func finish(cardID: UUID, sessionID: String, result: Result<Digest, ExtractionFailure>) {
        defer {
            running -= 1
            pump()
        }

        guard var card = card(withID: cardID, sessionID: sessionID) else { return }

        switch result {
        case let .success(digest):
            card.state = .ready(digest)
        case let .failure(failure):
            card.state = .failed(failure)
        }
        card.resolvedAt = Date()

        let persist = persistTerminal(card)
        card = persist.card
        setCard(card)

        trace?(String(format: "stop→digest %.2fs", card.stopToDigest ?? 0))
        onResolved?(card)

        // When the save failed, the durable copy is still `.extracting` and replay will skip it, so a crash loses this write.
        // Schedule anyway, but name the risk.
        if !persist.persisted, case .ready = card.state {
            recordStoreError(
                "\(card.sessionID): the resolved card could not be saved, so its fact write is not "
                + "recoverable if Bicycle exits before the write lands",
                key: "unpersistedterminal:\(card.sessionID)"
            )
        }

        scheduleDispatchedRecord(card: card)
    }

    private func scheduleDispatchedRecord(card: OutcomeCard) {
        guard let facts, case let .ready(digest) = card.state else { return }
        scheduleFactRecording(for: card, digest: digest, facts: facts)
    }

    /// Stamps `factsRecordedAt` on `.saved` or `.skipped`; otherwise the next launch replays it.
    /// Safe to repeat: summaries dedupe on `turnID` and `MetadataOpApplier` ids are deterministic.
    private func scheduleFactRecording(for card: OutcomeCard, digest: Digest, facts: FactStoreWriting) {
        let cardID = card.id
        let sessionID = card.sessionID
        let turnID = TurnIdentity.id(for: card.window, sessionID: card.sessionID)
        let job = BackgroundJobResult(
            boardID: card.boardID,
            jobID: turnID,
            brief: card.briefExcerpt,
            sessionID: sessionID,
            repoPath: card.repoPath,
            finishedAt: card.resolvedAt ?? Date(),
            content: .dispatch(digest, card.window)
        )
        factQueue.async { [weak self] in
            facts.recordJobFinished(job) { [weak self] outcome in
                if outcome.marksRecorded {
                    self?.markFactsRecorded(cardID: cardID, sessionID: sessionID)
                } else if let detail = Self.failureDetail(outcome) {
                    self?.recordStoreFailure(detail, kind: .dispatched, sessionID: sessionID, turnID: turnID)
                }
                self?.notifyFactWorkDidFinish("dispatched")
            }
        }
    }

    /// Guards on `factsRecordedAt == nil` so a second success does not re-stamp. A failed persist just means one idempotent replay next launch.
    private nonisolated func markFactsRecorded(cardID: UUID, sessionID: String) {
        Task { @MainActor in
            self.applyFactsRecorded(cardID: cardID, sessionID: sessionID)
        }
    }

    private func applyFactsRecorded(cardID: UUID, sessionID: String) {
        guard var card = card(withID: cardID, sessionID: sessionID), card.factsRecordedAt == nil else { return }
        card.factsRecordedAt = Date()
        card = persistTerminal(card).card
        setCard(card)
    }

    // MARK: - Retry

    /// Re-reads the stored `TurnWindow`, so a rewritten transcript yields `.sourceWindowLost`, not another turn.
    public func retry(cardID: UUID) {
        guard let existing = card(withID: cardID), existing.canRetry else { return }

        var card = existing
        card.state = .extracting
        card.resolvedAt = nil

        setCard(card)
        card = persistNewCard(card)
        setCard(card)

        if card.isTerminal {
            onResolved?(card)
            return
        }

        waiting.append(card.id)
        pump()
    }

    // MARK: - Launch

    /// Repairs `.extracting` cards to `.interrupted` here only, never on the `upsert` path.
    /// Enqueues nothing: the extraction may be why Canvas quit.
    public func loadFromDisk() {
        do {
            let (sessions, errors) = try store.loadAll()
            for error in errors { recordStoreError(error.localizedDescription) }

            var repaired: [String: [OutcomeCard]] = [:]
            for sessionID in sessions.keys {
                do {
                    repaired[sessionID] = try store.loadRepairingInFlight(sessionID: sessionID)
                } catch {
                    recordStoreError(error.localizedDescription)
                    repaired[sessionID] = sessions[sessionID]
                }
            }
            cards = repaired
        } catch {
            recordStoreError(error.localizedDescription)
        }

        // Replays fact writes a previous launch never confirmed.
        reconstructUnrecordedFacts()
    }

    // MARK: - Reading cards

    public func cards(for sessionID: String?) -> [OutcomeCard] {
        guard let sessionID else { return [] }
        return cards[sessionID] ?? []
    }

    /// Backs the sidebar's Archive, which outlives the session.
    public var archivedSessions: [(sessionID: String, name: String, latest: Date)] {
        cards.compactMap { sessionID, list -> (sessionID: String, name: String, latest: Date)? in
            guard let newest = list.max(by: { $0.stoppedAt < $1.stoppedAt }) else { return nil }
            return (sessionID: sessionID, name: newest.sessionName, latest: newest.stoppedAt)
        }
        .sorted { $0.latest > $1.latest }
    }

    // MARK: - Fact store

    /// Unbounded; termination uses `drainFactWork(timeout:)`.
    public func drainFactWork() {
        factQueue.sync {}
    }

    /// Blocks the calling thread up to `timeout` so a hung fact store cannot hang quitting. Returns whether it drained.
    /// Also waits for a `FactStoreDraining` writer's own runs, whose stamps cannot land while the main thread is blocked.
    @discardableResult
    nonisolated public func drainFactWork(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let semaphore = DispatchSemaphore(value: 0)
        factQueue.async { semaphore.signal() }
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return false }
        guard let draining = facts as? any FactStoreDraining else { return true }
        return draining.drain(timeout: max(0, deadline.timeIntervalSinceNow))
    }

    // MARK: - Reconstructing unrecorded facts

    /// Label for `storeErrors` lines and diagnostics only.
    private enum FactWorkKind: String {
        case typed
        case dispatched
    }

    /// Within a session: by `resolvedAt`, the original enqueue order; metadata ops are order-sensitive.
    /// Between sessions: most backlog first, then round-robin, since only a session near the abandon ceiling can lose work.
    /// Cards past the budget keep `factsRecordedAt == nil` and are replayed next launch.
    nonisolated static func replayPlan(
        cards: [String: [OutcomeCard]], budget: Int
    ) -> (scheduled: [(sessionID: String, card: OutcomeCard, digest: Digest)], deferred: Int) {
        var queues: [String: [(OutcomeCard, Digest)]] = [:]
        for (sessionID, sessionCards) in cards {
            let replayable = sessionCards.compactMap { card -> (OutcomeCard, Digest)? in
                guard case let .ready(digest) = card.state,
                      card.factsRecordedAt == nil,
                      // Abandoned: re-scheduling it is the endless retry the marker stops.
                      card.factsAbandonedAt == nil
                else { return nil }
                return (card, digest)
            }
            queues[sessionID] = replayable.sorted { lhs, rhs in
                // The fallback only keeps the comparator total for test fixtures.
                let lhsAt = lhs.0.resolvedAt ?? lhs.0.stoppedAt
                let rhsAt = rhs.0.resolvedAt ?? rhs.0.stoppedAt
                if lhsAt != rhsAt { return lhsAt < rhsAt }
                return lhs.0.id.uuidString < rhs.0.id.uuidString
            }
        }

        let sessionIDs = queues.keys.sorted { lhs, rhs in
            let lhsCount = queues[lhs]?.count ?? 0
            let rhsCount = queues[rhs]?.count ?? 0
            if lhsCount != rhsCount { return lhsCount > rhsCount }
            return lhs < rhs
        }

        var scheduled: [(sessionID: String, card: OutcomeCard, digest: Digest)] = []
        var remaining = budget
        var cursor = 0
        while remaining > 0, !sessionIDs.isEmpty, queues.values.contains(where: { !$0.isEmpty }) {
            let sessionID = sessionIDs[cursor % sessionIDs.count]
            cursor += 1
            guard var queue = queues[sessionID], !queue.isEmpty else { continue }
            let (card, digest) = queue.removeFirst()
            queues[sessionID] = queue
            remaining -= 1
            scheduled.append((sessionID, card, digest))
        }
        return (scheduled, queues.values.reduce(0) { $0 + $1.count })
    }

    private func reconstructUnrecordedFacts() {
        guard let facts else { return }
        // Retention bounds each file, not the number of files, so the work needs a global budget.
        let plan = Self.replayPlan(cards: cards, budget: Self.maxReplayPerLaunch)
        for entry in plan.scheduled {
            scheduleFactRecording(for: entry.card, digest: entry.digest, facts: facts)
        }

        for sessionID in cards.keys.sorted() {
            guard let sessionCards = cards[sessionID] else { continue }
            let unrecorded = sessionCards.filter {
                if case .ready = $0.state { return $0.factsRecordedAt == nil && $0.factsAbandonedAt == nil }
                return false
            }.count
            // A backlog past `maxCards` means writes stopped landing; say so.
            if unrecorded > CanvasStore.maxCards {
                recordStoreError(
                    "\(sessionID): \(unrecorded) turns are still waiting on a fact-store write "
                    + "(display bound is \(CanvasStore.maxCards)) — writes appear to have stopped landing",
                    key: "backlog:\(sessionID)"
                )
            }
            noteAbandonedFacts(in: sessionCards, sessionID: sessionID)
        }

        if plan.deferred > 0 {
            recordStoreError(
                "\(plan.deferred) unrecorded fact write(s) deferred past this launch's budget of "
                + "\(Self.maxReplayPerLaunch) — they stay unrecorded and are picked up next launch",
                key: "replaydeferred"
            )
        }
    }

    /// For store-level failures, not rejected metadata ops.
    private nonisolated func recordStoreFailure(
        _ detail: String, kind: FactWorkKind, sessionID: String, turnID: String
    ) {
        Task { @MainActor in
            self.recordStoreError(
                "\(kind.rawValue) fact work for \(sessionID)#\(turnID) failed: \(detail)",
                // Keyed by session and kind, not turn, so a broken store yields one line.
                key: "factwork:\(sessionID):\(kind.rawValue)"
            )
        }
    }

    // MARK: - In-memory bookkeeping

    private func setCard(_ card: OutcomeCard) {
        var list = cards[card.sessionID] ?? []
        if let index = list.firstIndex(where: { $0.id == card.id }) {
            list[index] = card
        } else {
            list.insert(card, at: 0)
        }
        cards[card.sessionID] = list
    }

    private func card(withID id: UUID) -> OutcomeCard? {
        for list in cards.values {
            if let found = list.first(where: { $0.id == id }) { return found }
        }
        return nil
    }

    private func card(withID id: UUID, sessionID: String) -> OutcomeCard? {
        cards[sessionID]?.first(where: { $0.id == id })
    }

    // MARK: - Persistence helpers

    /// A write failure rewrites the card to `.failed(.notPersisted)`; a corrupt file is quarantined and the upsert retried once.
    private func persistNewCard(_ card: OutcomeCard) -> OutcomeCard {
        do {
            try store.upsert(card)
            return card
        } catch {
            var lastError = error
            if isUnreadable(error) {
                do {
                    _ = try store.quarantine(sessionID: card.sessionID)
                    try store.upsert(card)
                    return card
                } catch {
                    lastError = error
                }
            }
            recordStoreError(lastError.localizedDescription)
            return terminalStoreFailure(card, detail: lastError.localizedDescription)
        }
    }

    /// A write failure keeps the real state: the extraction already ran and was billed.
    private func persistTerminal(_ card: OutcomeCard) -> (card: OutcomeCard, persisted: Bool) {
        do {
            noteAbandonedFacts(in: try store.upsert(card), sessionID: card.sessionID)
            return (card, true)
        } catch {
            recordStoreError(error.localizedDescription)
            return (card, false)
        }
    }

    /// Called from launch and persist: the next save trims an abandoned card, often before the next launch.
    private func noteAbandonedFacts(in sessionCards: [OutcomeCard], sessionID: String) {
        let abandoned = sessionCards.filter { $0.factsAbandonedAt != nil }
        guard !abandoned.isEmpty else { return }
        recordStoreError(
            "\(sessionID): gave up on the fact-store write for \(abandoned.count) turn(s) after the "
            + "unconfirmed backlog passed \(CanvasStore.maxUnconfirmedRetained) — those turns are not in the fact store",
            key: "abandoned:\(sessionID)"
        )
    }

    private func isUnreadable(_ error: Error) -> Bool {
        if case StoreError.unreadable = error { return true }
        return false
    }

    private func terminalStoreFailure(_ card: OutcomeCard, detail: String) -> OutcomeCard {
        var failed = card
        failed.state = .failed(.notPersisted(detail))
        failed.resolvedAt = failed.resolvedAt ?? Date()
        return failed
    }
}
