import Base
import Work
import Foundation

/// History only: dispatches that never became cards and full briefs are not recoverable. Skips
/// sessions already in the ledger.
public enum JournalBackfill {

    @discardableResult
    public static func runIfNeeded(journal: Journal, legacy: OutcomeStore) -> Int {
        guard let (sessions, _) = try? legacy.loadAll(), !sessions.isEmpty else { return 0 }
        let known = Set((try? journal.sessionIDs()) ?? [])
        var migrated = 0
        for (sessionID, cards) in sessions where !known.contains(sessionID) {
            // Oldest first, so ids ascend with time as live events do.
            for card in cards.sorted(by: { $0.stoppedAt < $1.stoppedAt }) {
                for kind in events(reconstructedFrom: card) {
                    _ = try? journal.append(JournalEvent(at: kind.at, sessionID: sessionID,
                                                         boardID: card.boardID, kind: kind.kind))
                }
                migrated += 1
            }
        }
        return migrated
    }

    /// Stamped with the card's own times, not the backfill time.
    static func events(reconstructedFrom card: OutcomeCard) -> [(at: Date, kind: JournalEvent.Kind)] {
        var out: [(Date, JournalEvent.Kind)] = [
            (card.stoppedAt, .extractionStarted(
                cardID: card.id, repoPath: card.repoPath, sessionName: card.sessionName,
                briefExcerpt: card.briefExcerpt, window: card.window,
                dispatchedAt: card.dispatchedAt, stoppedAt: card.stoppedAt)),
        ]
        let resolved = card.resolvedAt ?? card.stoppedAt
        switch card.state {
        case .extracting:
            // Still extracting when the ledger arrived: Canvas quit on it.
            out.append((resolved, .extractionInterrupted(cardID: card.id, reason: "Predates the ledger; Bicycle quit before this finished")))
        case let .ready(digest):
            out.append((resolved, .digestReady(cardID: card.id, digest: digest, truncated: card.truncated)))
        case let .failed(failure):
            out.append((resolved, .extractionFailed(cardID: card.id, failure: failure)))
        case let .interrupted(reason):
            out.append((resolved, .extractionInterrupted(cardID: card.id, reason: reason)))
        }
        if let at = card.factsRecordedAt { out.append((at, .factsRecorded(cardID: card.id))) }
        if let at = card.factsAbandonedAt { out.append((at, .factsAbandoned(cardID: card.id))) }
        return out.map { (at: $0.0, kind: $0.1) }
    }
}
