import Base
import Crypto
import Foundation

/// Ops in a batch are judged individually; a later rejection never rolls back an earlier op.
public enum MetadataOpOutcome: Sendable, Equatable {
    /// `compacted`: `keyDecisions` ids dropped to fit a `retire`. Always empty for `add`/`amend`, which never compact.
    case applied(op: MetadataOp, compacted: [String])
    /// A rejected op leaves the block unchanged.
    case rejected(op: MetadataOp, reason: RejectionReason)

    /// `.malformedOp` and `.repoUnavailable` come from `FactStorePass`, not the applier; kept here so callers branch on one type.
    public enum RejectionReason: Sendable, Equatable {
        case unknownField
        case unknownEntry
        case missingText
        case missingID
        /// Unreachable in practice (unknown kinds never decode) but kept so callers need no special case.
        case unknownKind
        /// Even after compaction, the rendered block would exceed `FactStoreDocument.Budget.metadata`.
        case wouldExceedBudget
        case malformedOp(String)
        case repoUnavailable
    }
}

/// Pure: returns a new block. The caller persists it inside a `FactStore.withLockedDocument` transaction.
public enum MetadataOpApplier {

    /// Each op is judged against the block after every earlier op. Entry ids derive from `turnID`
    /// and op index, so replaying the same ops is a no-op; call once per turn.
    public static func apply(
        _ ops: [MetadataOp],
        turnID: String,
        to block: MetadataBlock,
        repoRoot: URL,
        commonDir: URL?,
        now: Date
    ) -> (MetadataBlock, [MetadataOpOutcome]) {
        var current = block
        var outcomes: [MetadataOpOutcome] = []
        outcomes.reserveCapacity(ops.count)
        let nowString = isoString(from: now)

        for (opIndex, op) in ops.enumerated() {
            let (nextBlock, outcome) = applyOne(
                op, turnID: turnID, opIndex: opIndex, to: current,
                repoRoot: repoRoot, commonDir: commonDir, nowString: nowString
            )
            current = nextBlock
            outcomes.append(outcome)
        }
        return (current, outcomes)
    }

    // MARK: - Per-kind application

    private static func applyOne(
        _ op: MetadataOp,
        turnID: String,
        opIndex: Int,
        to block: MetadataBlock,
        repoRoot: URL,
        commonDir: URL?,
        nowString: String
    ) -> (MetadataBlock, MetadataOpOutcome) {
        switch op.kind {
        case .add:
            return applyAdd(
                op, turnID: turnID, opIndex: opIndex, to: block,
                repoRoot: repoRoot, commonDir: commonDir, nowString: nowString
            )
        case .amend:
            return applyAmend(op, to: block, repoRoot: repoRoot, commonDir: commonDir, nowString: nowString)
        case .retire:
            return applyRetire(
                op, turnID: turnID, opIndex: opIndex, to: block,
                repoRoot: repoRoot, commonDir: commonDir, nowString: nowString
            )
        }
    }

    /// Never compacts; an over-budget `add` is refused. An existing entry with the same deterministic id means already applied.
    private static func applyAdd(
        _ op: MetadataOp,
        turnID: String,
        opIndex: Int,
        to block: MetadataBlock,
        repoRoot: URL,
        commonDir: URL?,
        nowString: String
    ) -> (MetadataBlock, MetadataOpOutcome) {
        guard let field = Field(rawValue: op.field) else {
            return (block, .rejected(op: op, reason: .unknownField))
        }
        guard let rawText = op.text, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (block, .rejected(op: op, reason: .missingText))
        }

        let id = deterministicID(prefix: field.idPrefix, turnID: turnID, field: op.field, opIndex: opIndex)
        if field.entries(in: block).contains(where: { $0.id == id }) {
            return (block, .applied(op: op, compacted: []))
        }

        let resolvedSource = resolveSource(op.source, repoRoot: repoRoot, commonDir: commonDir)
        let (cappedText, shortened) = FactStoreDocument.capped(rawText, to: field.cap)
        let entry = Entry(
            id: id,
            text: cappedText,
            source: resolvedSource,
            addedAt: nowString,
            shortened: shortened
        )

        var candidate = block
        field.setEntries(field.entries(in: block) + [entry], in: &candidate)

        guard renderedMetadataLength(of: candidate) <= FactStoreDocument.Budget.metadata else {
            return (block, .rejected(op: op, reason: .wouldExceedBudget))
        }
        return (candidate, .applied(op: op, compacted: []))
    }

    /// Keeps `id` and `addedAt`. Never compacts.
    private static func applyAmend(
        _ op: MetadataOp,
        to block: MetadataBlock,
        repoRoot: URL,
        commonDir: URL?,
        nowString: String
    ) -> (MetadataBlock, MetadataOpOutcome) {
        guard let field = Field(rawValue: op.field) else {
            return (block, .rejected(op: op, reason: .unknownField))
        }
        guard let id = op.id, !id.isEmpty else {
            return (block, .rejected(op: op, reason: .missingID))
        }
        var entries = field.entries(in: block)
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return (block, .rejected(op: op, reason: .unknownEntry))
        }
        guard let rawText = op.text, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (block, .rejected(op: op, reason: .missingText))
        }

        let resolvedSource = resolveSource(op.source, repoRoot: repoRoot, commonDir: commonDir)
        let (cappedText, shortened) = FactStoreDocument.capped(rawText, to: field.cap)

        entries[index].text = cappedText
        entries[index].source = resolvedSource
        entries[index].shortened = shortened

        var candidate = block
        field.setEntries(entries, in: &candidate)

        guard renderedMetadataLength(of: candidate) <= FactStoreDocument.Budget.metadata else {
            return (block, .rejected(op: op, reason: .wouldExceedBudget))
        }
        return (candidate, .applied(op: op, compacted: []))
    }

    /// The record id is checked first: if present, this retire already committed. Over budget it
    /// drops the oldest earlier retirement records, else the op is rejected unchanged.
    private static func applyRetire(
        _ op: MetadataOp,
        turnID: String,
        opIndex: Int,
        to block: MetadataBlock,
        repoRoot: URL,
        commonDir: URL?,
        nowString: String
    ) -> (MetadataBlock, MetadataOpOutcome) {
        guard let field = Field(rawValue: op.field) else {
            return (block, .rejected(op: op, reason: .unknownField))
        }
        guard let id = op.id, !id.isEmpty else {
            return (block, .rejected(op: op, reason: .missingID))
        }

        // The record id depends only on turn, field and index, so a committed replay short-circuits here.
        let retirementRecordID = deterministicID(prefix: "ret", turnID: turnID, field: op.field, opIndex: opIndex)
        if block.keyDecisions.contains(where: { $0.id == retirementRecordID }) {
            return (block, .applied(op: op, compacted: []))
        }

        var sourceEntries = field.entries(in: block)
        guard let index = sourceEntries.firstIndex(where: { $0.id == id }) else {
            return (block, .rejected(op: op, reason: .unknownEntry))
        }
        guard let reason = op.text, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (block, .rejected(op: op, reason: .missingText))
        }

        let retiredEntry = sourceEntries[index]
        sourceEntries.remove(at: index)

        let resolvedSource = resolveSource(op.source, repoRoot: repoRoot, commonDir: commonDir)
        let (excerpt, excerptShortened) = FactStoreDocument.capped(
            retiredEntry.text, to: FactStoreDocument.Caps.keyDecisionEntry
        )
        let composed = "Retired \(op.field) entry [\(retiredEntry.id)]: \"\(excerpt)\" — \(reason)"
        let (recordText, recordShortened) = FactStoreDocument.capped(
            composed, to: FactStoreDocument.Caps.keyDecisionEntry
        )

        let retirementRecord = Entry(
            id: retirementRecordID,
            text: recordText,
            source: resolvedSource,
            addedAt: nowString,
            shortened: excerptShortened || recordShortened,
            retirement: Entry.Retirement(
                retiredID: retiredEntry.id,
                retiredField: op.field,
                retiredExcerpt: excerpt,
                reason: reason
            )
        )

        var candidate = block
        field.setEntries(sourceEntries, in: &candidate)
        candidate.keyDecisions.append(retirementRecord)

        if renderedMetadataLength(of: candidate) <= FactStoreDocument.Budget.metadata {
            return (candidate, .applied(op: op, compacted: []))
        }

        // Only records that existed before this op may be dropped, never the one it just appended.
        let existingRetirementIDs = Set(
            block.keyDecisions.filter { $0.retirement != nil }.map(\.id)
        )

        var compactedKeyDecisions = candidate.keyDecisions
        var compactedIDs: [String] = []

        while true {
            var measuring = candidate
            measuring.keyDecisions = compactedKeyDecisions
            if renderedMetadataLength(of: measuring) <= FactStoreDocument.Budget.metadata {
                var finalBlock = candidate
                finalBlock.keyDecisions = compactedKeyDecisions
                return (finalBlock, .applied(op: op, compacted: compactedIDs))
            }
            guard let dropIndex = compactedKeyDecisions.firstIndex(where: {
                existingRetirementIDs.contains($0.id) && $0.retirement != nil
            }) else {
                return (block, .rejected(op: op, reason: .wouldExceedBudget))
            }
            compactedIDs.append(compactedKeyDecisions[dropIndex].id)
            compactedKeyDecisions.remove(at: dropIndex)
        }
    }

    // MARK: - Shared helpers

    private static func resolveSource(_ source: String, repoRoot: URL, commonDir: URL?) -> String {
        SourceResolver.resolve(
            source,
            repoRoot: repoRoot,
            commonDir: commonDir,
            knownCommits: [],
            walkShortfall: nil
        )
    }

    /// Measured as the budget is defined: `FactStoreRenderer.metadata` output.
    private static func renderedMetadataLength(of block: MetadataBlock) -> Int {
        let measuring = FactStoreDocument(
            sessionID: "", repoPath: "", metadata: block, metadataOrigin: .cache
        )
        return FactStoreRenderer.metadata(measuring).count
    }

    /// Deterministic from `(turnID, field, opIndex)` so a replayed op finds its own id. 64 bits: a
    /// collision silently drops an op, and longer ids spend the character budget.
    private static func deterministicID(prefix: String, turnID: String, field: String, opIndex: Int) -> String {
        let seed = "\(turnID)\u{1F}\(field)\u{1F}\(opIndex)"
        let hash = SHA256.hash(data: Data(seed.utf8))
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(hex.prefix(16))"
    }

    /// A fresh formatter per call: `ISO8601DateFormatter` is not `Sendable`.
    private static func isoString(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    // MARK: - Field addressing

    /// `productIntent` is unsourced, so ops naming it are rejected `.unknownField`. Not private so
    /// `DigestExtractor` can reject unknown fields early.
    public enum Field: String {
        case architecture
        case keyDecisions
        case invariants
        case openQuestions

        var cap: Int {
            switch self {
            case .architecture: return FactStoreDocument.Caps.architectureEntry
            case .keyDecisions: return FactStoreDocument.Caps.keyDecisionEntry
            case .invariants: return FactStoreDocument.Caps.invariantEntry
            case .openQuestions: return FactStoreDocument.Caps.openQuestionEntry
            }
        }

        /// Cosmetic only.
        var idPrefix: String {
            switch self {
            case .architecture: return "arch"
            case .keyDecisions: return "dec"
            case .invariants: return "inv"
            case .openQuestions: return "q"
            }
        }

        func entries(in block: MetadataBlock) -> [Entry] {
            switch self {
            case .architecture: return block.architecture
            case .keyDecisions: return block.keyDecisions
            case .invariants: return block.invariants
            case .openQuestions: return block.openQuestions
            }
        }

        func setEntries(_ entries: [Entry], in block: inout MetadataBlock) {
            switch self {
            case .architecture: block.architecture = entries
            case .keyDecisions: block.keyDecisions = entries
            case .invariants: block.invariants = entries
            case .openQuestions: block.openQuestions = entries
            }
        }
    }
}
