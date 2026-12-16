import Base
import Work
import Foundation

/// `upsert` diffs the incoming card against the folded one and appends only the transitions; an unchanged card appends nothing.
public struct JournalOutcomeStore: OutcomeStore {
    private let journal: Journal

    public init(journal: Journal) {
        self.journal = journal
    }

    public func load(sessionID: String) throws -> [OutcomeCard] {
        try journal.cards(sessionID: sessionID)
    }

    /// Call only at launch: it would race a live extraction.
    public func loadRepairingInFlight(sessionID: String) throws -> [OutcomeCard] {
        try journal.repairInFlight(sessionID: sessionID, reason: "Bicycle quit before this finished")
        return try journal.cards(sessionID: sessionID)
    }

    @discardableResult
    public func upsert(_ card: OutcomeCard) throws -> [OutcomeCard] {
        let existing = try journal.cards(sessionID: card.sessionID).first { $0.id == card.id }
        for kind in Self.transitions(from: existing, to: card) {
            // The board lets the fold restore it and the launch replay hand it to the fact-store writer.
            try journal.append(JournalEvent(sessionID: card.sessionID, boardID: card.boardID, kind: kind))
        }
        return try journal.cards(sessionID: card.sessionID)
    }

    /// `nil` before means a new card: `extractionStarted` goes first.
    static func transitions(from before: OutcomeCard?, to after: OutcomeCard) -> [JournalEvent.Kind] {
        var out: [JournalEvent.Kind] = []
        if before == nil {
            out.append(.extractionStarted(
                cardID: after.id, repoPath: after.repoPath, sessionName: after.sessionName,
                briefExcerpt: after.briefExcerpt, window: after.window,
                dispatchedAt: after.dispatchedAt, stoppedAt: after.stoppedAt))
        }
        if before?.state != after.state {
            switch after.state {
            case .extracting:
                // Retry resets the same card; the ledger records a fresh start on the same id.
                if before != nil {
                    out.append(.extractionStarted(
                        cardID: after.id, repoPath: after.repoPath, sessionName: after.sessionName,
                        briefExcerpt: after.briefExcerpt, window: after.window,
                        dispatchedAt: after.dispatchedAt, stoppedAt: after.stoppedAt))
                }
            case let .ready(digest):
                out.append(.digestReady(cardID: after.id, digest: digest, truncated: after.truncated))
            case let .failed(failure):
                out.append(.extractionFailed(cardID: after.id, failure: failure))
            case let .interrupted(reason):
                out.append(.extractionInterrupted(cardID: after.id, reason: reason))
            }
        }
        if before?.factsRecordedAt == nil, after.factsRecordedAt != nil {
            out.append(.factsRecorded(cardID: after.id))
        }
        if before?.factsAbandonedAt == nil, after.factsAbandonedAt != nil {
            out.append(.factsAbandoned(cardID: after.id))
        }
        return out
    }

    public func loadAll() throws -> ([String: [OutcomeCard]], [StoreError]) {
        var out: [String: [OutcomeCard]] = [:]
        var errors: [StoreError] = []
        for sessionID in try journal.sessionIDs() {
            let cards = try journal.cards(sessionID: sessionID)
            if !cards.isEmpty { out[sessionID] = cards }
            for q in try journal.quarantined(sessionID: sessionID) {
                if case let .quarantined(id, _, detail) = q.kind {
                    errors.append(.unreadable(sessionID: sessionID, detail: "event \(id): \(detail)"))
                }
            }
        }
        return (out, errors)
    }

    /// Removes card rows with no `boardID` (see `Journal.cardKinds`), keyed by session.
    @discardableResult
    public func purge(sessionID: String) throws -> Int {
        try journal.purgeCards(sessionID: sessionID)
    }

    /// Nothing to move aside: an unreadable row is already a `.quarantined` event in place.
    @discardableResult
    public func quarantine(sessionID: String) throws -> URL {
        URL(fileURLWithPath: "/dev/null")
    }
}
