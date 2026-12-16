import Base
import Runtime
import KnowledgeBase
import Foundation

/// `repoPath` is optional: a card retried after relaunch may have lost its cwd, and its summary must still land.
public protocol FactStoreWriting: Sendable {
    /// The summary and the metadata ops are separate writes; a bad op never costs the turn its summary.
    @discardableResult
    func recordDispatched(
        sessionID: String,
        repoPath: String?,
        turnID: String,
        digest: Digest,
        at: Date
    ) -> FactStorePass.PassResult

    @discardableResult
    func recordTyped(
        sessionID: String,
        repoPath: String?,
        turnID: String,
        message: String,
        at: Date
    ) -> FactStorePass.PassResult

    /// Called once per finished job, on any thread; may complete asynchronously.
    func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void)
}

/// For writers that complete after `recordJobFinished` returns, so an empty queue proves nothing.
public protocol FactStoreDraining: FactStoreWriting {
    func drain(timeout: TimeInterval) -> Bool
}

extension FactStoreWriting {
    /// Lookups are not written and complete `.skipped`. The completion runs before this returns.
    public func forwardJobToRecordMethods(
        _ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void
    ) {
        let result: FactStorePass.PassResult
        switch job.content {
        case let .dispatch(digest, _):
            result = recordDispatched(sessionID: job.sessionID, repoPath: job.repoPath, turnID: job.jobID,
                                      digest: digest, at: job.finishedAt)
        case let .typed(message):
            result = recordTyped(sessionID: job.sessionID, repoPath: job.repoPath, turnID: job.jobID,
                                 message: message, at: job.finishedAt)
        case .lookup:
            completion(.skipped("fact store does not record lookups"))
            return
        }
        completion(result.storeFailure.map { .failed($0) } ?? .saved)
    }
}

/// The only turn-time writer; spawns no model call. At most two `withLockedDocument` transactions:
/// the summary always commits before metadata ops are considered.
public struct FactStorePass: FactStoreWriting {
    public let store: FactStore
    public let cache: MetadataCache

    /// `AppModel` wires this to the Activity log.
    public var onIssue: (@Sendable (String) -> Void)?

    public init(
        store: FactStore = FactStore(),
        cache: MetadataCache = MetadataCache(),
        onIssue: (@Sendable (String) -> Void)? = nil
    ) {
        self.store = store
        self.cache = cache
        self.onIssue = onIssue
    }

    // MARK: - FactStoreWriting

    @discardableResult
    public func recordDispatched(
        sessionID: String,
        repoPath: String?,
        turnID: String,
        digest: Digest,
        at: Date
    ) -> PassResult {
        let text = Self.summaryText(from: digest)
        let (cappedText, shortened) = FactStoreDocument.capped(text, to: FactStoreDocument.Caps.summaryEntry)
        let summary = Summary(
            turnID: turnID, at: Self.isoSecondString(at), kind: .dispatched, text: cappedText, shortened: shortened
        )

        var storeFailure: String?
        appendSummaryTransaction(summary, sessionID: sessionID, repoPath: repoPath, at: at, storeFailure: &storeFailure)

        let opOutcomes = applyMetadataOps(
            digest: digest, sessionID: sessionID, repoPath: repoPath, turnID: turnID, at: at, storeFailure: &storeFailure
        )

        return PassResult(opOutcomes: opOutcomes, storeFailure: storeFailure)
    }

    @discardableResult
    public func recordTyped(
        sessionID: String,
        repoPath: String?,
        turnID: String,
        message: String,
        at: Date
    ) -> PassResult {
        let (cappedText, shortened) = FactStoreDocument.capped(message, to: FactStoreDocument.Caps.summaryEntry)
        let summary = Summary(
            turnID: turnID, at: Self.isoSecondString(at), kind: .typed, text: cappedText, shortened: shortened
        )

        var storeFailure: String?
        appendSummaryTransaction(summary, sessionID: sessionID, repoPath: repoPath, at: at, storeFailure: &storeFailure)

        return PassResult(opOutcomes: [], storeFailure: storeFailure)
    }

    /// Completes synchronously, so a drained `factQueue` means a finished write.
    public func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        forwardJobToRecordMethods(job, completion: completion)
    }

    // MARK: - Transaction 1: the summary

    /// Drains deferred ops here because every `record*` call runs this, so a session that only types still gets them.
    /// Never throws: a store failure must not block the metadata transaction.
    private func appendSummaryTransaction(
        _ summary: Summary,
        sessionID: String,
        repoPath: String?,
        at: Date,
        storeFailure: inout String?
    ) {
        let effectiveRepoPath = repoPath ?? ""
        do {
            let replayed: [MetadataOpOutcome] = try store.withLockedDocument(
                sessionID: sessionID, repoPath: effectiveRepoPath
            ) { document in
                Self.seedOrUpgrade(&document, repoPath: effectiveRepoPath, cache: cache)
                let replayed = Self.drainDeferredOps(&document, at: at)
                Self.appendSummary(summary, to: &document)
                return replayed
            }
            Self.reportRejections(replayed, prefix: "deferred metadata op", suffix: "rejected on replay", onIssue: onIssue)
        } catch {
            let detail = "\(error)"
            storeFailure = detail
            onIssue?(detail)
        }
    }

    // MARK: - Transaction 2: metadata ops

    /// Reported through `onIssue` after the transaction returns, never inside the lock.
    private struct MetadataTransactionResult {
        var judged: [MetadataOpOutcome] = []
        var replayed: [MetadataOpOutcome] = []
        var dropped: [DeferredMetadataOp] = []
    }

    /// `metadataOpIssues` are reported without opening the store. With no repo path every op is rejected.
    /// With a repo path but a `.pending` origin, ops are deferred on the document for `drainDeferredOps`.
    private func applyMetadataOps(
        digest: Digest,
        sessionID: String,
        repoPath: String?,
        turnID: String,
        at: Date,
        storeFailure: inout String?
    ) -> [MetadataOpOutcome] {
        guard !digest.metadataOps.isEmpty || !digest.metadataOpIssues.isEmpty else { return [] }

        var outcomes: [MetadataOpOutcome] = []

        for issue in digest.metadataOpIssues {
            let placeholder = MetadataOp(kind: .add, field: "", source: issue)
            outcomes.append(.rejected(op: placeholder, reason: .malformedOp(issue)))
            onIssue?(issue)
        }

        guard !digest.metadataOps.isEmpty else { return outcomes }

        guard let repoPath, !repoPath.isEmpty else {
            for op in digest.metadataOps {
                outcomes.append(.rejected(op: op, reason: .repoUnavailable))
                onIssue?("metadata op on field \(op.field) rejected: repo unavailable")
            }
            return outcomes
        }

        do {
            let result: MetadataTransactionResult = try store.withLockedDocument(
                sessionID: sessionID, repoPath: repoPath
            ) { document in
                Self.seedOrUpgrade(&document, repoPath: repoPath, cache: cache)

                var txResult = MetadataTransactionResult()
                txResult.replayed = Self.drainDeferredOps(&document, at: at)

                guard document.metadataOrigin != .pending else {
                    txResult.dropped = Self.deferOps(digest.metadataOps, turnID: turnID, at: at, into: &document)
                    return txResult
                }

                let repoRoot = URL(fileURLWithPath: repoPath)
                let commonDir = GitObjectReader.commonDir(forRepoAt: repoRoot)
                let (newBlock, opResults) = MetadataOpApplier.apply(
                    digest.metadataOps, turnID: turnID, to: document.metadata,
                    repoRoot: repoRoot, commonDir: commonDir, now: at
                )
                document.metadata = newBlock
                txResult.judged = opResults
                return txResult
            }

            outcomes.append(contentsOf: result.judged)
            Self.reportRejections(result.judged, prefix: "metadata op", suffix: "rejected", onIssue: onIssue)
            Self.reportRejections(result.replayed, prefix: "deferred metadata op", suffix: "rejected on replay", onIssue: onIssue)
            for dropped in result.dropped {
                onIssue?(
                    "metadata op on field \(dropped.op.field) (turn \(dropped.turnID)) dropped: "
                        + "deferred queue exceeded \(FactStoreDocument.Budget.deferredMetadataOps)"
                )
            }
        } catch {
            let detail = "\(error)"
            storeFailure = (storeFailure.map { $0 + "; " } ?? "") + detail
            onIssue?(detail)
        }

        return outcomes
    }

    private static func reportRejections(
        _ outcomes: [MetadataOpOutcome], prefix: String, suffix: String, onIssue: (@Sendable (String) -> Void)?
    ) {
        for outcome in outcomes {
            if case let .rejected(op, reason) = outcome {
                onIssue?("\(prefix) on field \(op.field) \(suffix): \(reason)")
            }
        }
    }

    /// Runs first in both transactions, so a deferred op is replayed on the next turn of either kind.
    /// Each op is judged once, finally; `metadataOrigin` never reverts to `.pending`.
    private static func drainDeferredOps(_ document: inout FactStoreDocument, at: Date) -> [MetadataOpOutcome] {
        guard document.metadataOrigin == .cache, !document.pendingMetadataOps.isEmpty else { return [] }
        guard !document.repoPath.isEmpty else { return [] }

        let deferred = document.pendingMetadataOps
        document.pendingMetadataOps = []

        let repoRoot = URL(fileURLWithPath: document.repoPath)
        let commonDir = GitObjectReader.commonDir(forRepoAt: repoRoot)

        // Grouped by turn and re-indexed from 0 so ids match an undeferred `apply`.
        // If FIFO dropped part of a turn's batch, ids can shift; worst case is a bounded duplicate entry.
        var block = document.metadata
        var outcomes: [MetadataOpOutcome] = []
        outcomes.reserveCapacity(deferred.count)

        var index = 0
        while index < deferred.count {
            let turnID = deferred[index].turnID
            var group: [MetadataOp] = []
            while index < deferred.count, deferred[index].turnID == turnID {
                group.append(deferred[index].op)
                index += 1
            }
            let (nextBlock, groupOutcomes) = MetadataOpApplier.apply(
                group, turnID: turnID, to: block, repoRoot: repoRoot, commonDir: commonDir, now: at
            )
            block = nextBlock
            outcomes.append(contentsOf: groupOutcomes)
        }

        document.metadata = block
        return outcomes
    }

    /// Persisted on the document so it survives a quit. FIFO-bounded by `Budget.deferredMetadataOps`; dropped ops are returned to report.
    private static func deferOps(
        _ ops: [MetadataOp], turnID: String, at: Date, into document: inout FactStoreDocument
    ) -> [DeferredMetadataOp] {
        guard !ops.isEmpty else { return [] }
        let stamp = isoSecondString(at)
        document.pendingMetadataOps.append(
            contentsOf: ops.map { DeferredMetadataOp(op: $0, turnID: turnID, deferredAt: stamp) }
        )

        var dropped: [DeferredMetadataOp] = []
        while document.pendingMetadataOps.count > FactStoreDocument.Budget.deferredMetadataOps {
            dropped.append(document.pendingMetadataOps.removeFirst())
        }
        return dropped
    }

    // MARK: - Seeding

    /// Runs first in every locked mutate; a no-op unless `.pending`. Reads `MetadataCache`, never writes it.
    public static func seedOrUpgrade(
        _ document: inout FactStoreDocument,
        repoPath: String,
        cache: MetadataCache
    ) {
        guard document.metadataOrigin == .pending else { return }
        guard !repoPath.isEmpty else { return }
        guard let block = cache.load(repoPath: repoPath) else { return }
        document.metadata = block
        document.metadataOrigin = .cache
    }

    // MARK: - Summary composition

    /// Built from `digest` alone, so the summary survives the transcript being deleted.
    public static func summaryText(from digest: Digest) -> String {
        var parts: [String] = [digest.summary]

        if !digest.changes.isEmpty {
            parts.append("Changes: " + digest.changes.joined(separator: "; "))
        }
        let verification = digest.verification.trimmingCharacters(in: .whitespacesAndNewlines)
        if !verification.isEmpty {
            parts.append("Verification: " + verification)
        }
        if !digest.blockers.isEmpty {
            parts.append("Blockers: " + digest.blockers.joined(separator: "; "))
        }

        return parts.joined(separator: "\n")
    }

    // MARK: - Appending and eviction

    /// Idempotent on `turnID`; a `.dispatched` summary replaces a `.typed` one in place, never the reverse.
    /// Same id with different text is a different turn, stored under the next free `<turnID>~<n>`.
    public static func appendSummary(_ summary: Summary, to document: inout FactStoreDocument) {
        guard let index = document.summaries.firstIndex(where: { $0.turnID == summary.turnID }) else {
            document.summaries.insert(summary, at: 0)
            evict(&document, protecting: summary.turnID)
            return
        }

        let existing = document.summaries[index]

        if existing.kind == .typed, summary.kind == .dispatched {
            document.summaries[index] = summary
            evict(&document, protecting: summary.turnID)
            return
        }

        if existing.kind == .dispatched, summary.kind == .typed {
            // A typed arrival never downgrades a dispatched entry.
            return
        }

        if existing.text == summary.text {
            return
        }

        let disambiguatedID = Self.nextDisambiguatedTurnID(base: summary.turnID, in: document)
        let disambiguated = Summary(
            turnID: disambiguatedID, at: summary.at, kind: summary.kind, text: summary.text, shortened: summary.shortened
        )
        document.summaries.insert(disambiguated, at: 0)
        evict(&document, protecting: disambiguatedID)
    }

    /// Reads only persisted summaries, so it stays correct across a relaunch.
    private static func nextDisambiguatedTurnID(base: String, in document: FactStoreDocument) -> String {
        var suffix = 1
        while document.summaries.contains(where: { $0.turnID == "\(base)~\(suffix)" }) {
            suffix += 1
        }
        return "\(base)~\(suffix)"
    }

    /// Measures rendered characters, not JSON. Never drops `protecting`.
    private static func evict(_ document: inout FactStoreDocument, protecting turnID: String) {
        while FactStoreRenderer.summaries(document).count > FactStoreDocument.Budget.summaries {
            guard let last = document.summaries.last, last.turnID != turnID else { break }
            document.summaries.removeLast()
        }
    }

    // MARK: - Timestamps

    /// A fresh formatter per call: `ISO8601DateFormatter` is not `Sendable`.
    private static func isoSecondString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

extension FactStorePass {
    public struct PassResult: Sendable, Equatable {
        public let opOutcomes: [MetadataOpOutcome]
        public let storeFailure: String?

        public init(opOutcomes: [MetadataOpOutcome] = [], storeFailure: String? = nil) {
            self.opOutcomes = opOutcomes
            self.storeFailure = storeFailure
        }
    }
}

/// Same formula for the typed and dispatched paths, so one turn gets one id.
/// Prefers `#<promptID>` (empty, never nil, when absent), then `@<endOffset>`, then `@t<ms timestamp>`.
public enum TurnIdentity {
    public static func id(for event: StopEvent) -> String {
        identity(
            sessionID: event.sessionID,
            promptID: event.promptID,
            transcriptEndOffset: event.transcriptEndOffset,
            receivedAt: event.receivedAt
        )
    }

    /// The timestamp fallback is unreachable here: `endOffset` is always present.
    public static func id(for window: TurnWindow, sessionID: String) -> String {
        identity(
            sessionID: sessionID,
            promptID: window.promptID,
            transcriptEndOffset: window.endOffset,
            receivedAt: nil
        )
    }

    private static func identity(
        sessionID: String,
        promptID: String,
        transcriptEndOffset: UInt64?,
        receivedAt: Date?
    ) -> String {
        if !promptID.isEmpty {
            return "\(sessionID)#\(promptID)"
        }
        if let transcriptEndOffset {
            return "\(sessionID)@\(transcriptEndOffset)"
        }
        // Kept pure; `FactStorePass.appendSummary` disambiguates collisions from persisted state, which survives a relaunch.
        return "\(sessionID)@t\(millisecondString(receivedAt ?? Date()))"
    }

    private static func millisecondString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
