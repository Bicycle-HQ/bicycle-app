import Base
import Runtime
import KnowledgeBase
import Foundation

/// Matches a `Stop` event to its brief by turn identity (`promptId` == `prompt_id`), not by session or text:
/// a busy session's earlier turn would otherwise claim a newer brief.
public final class DispatchTracker {

    public struct Correlation: Sendable {
        public let dispatch: PendingDispatch
        public let event: StopEvent
    }

    /// Oldest first, per session.
    private var pending: [String: [PendingDispatch]] = [:]

    /// The spool deletes delivered events, so an event not yet correlatable is kept and retried.
    private var unmatched: [(event: StopEvent, firstSeen: Date)] = []

    /// Longer than any plausible transcript-write delay.
    public static let unmatchedRetryWindow: TimeInterval = 120
    public static let maxUnmatched = 200

    /// Then the dispatch is reported indeterminate rather than left spinning.
    public static let pendingExpiry: TimeInterval = 15 * 60

    /// Correlation needs `prompt_id`; without it completion detection cannot work.
    public private(set) var sawEventWithoutPromptID = false

    /// `nil` keeps state in memory. Correlation state is not persisted: the spool already deleted its events.
    private let ledger: DispatchLedger?

    /// Memory still updates when a ledger write fails.
    public var onLedgerError: ((String) -> Void)?

    /// Lets observers follow a dispatch's life without this class knowing about transcripts or panes.
    public var onRecorded: ((String, PendingDispatch) -> Void)?

    /// Fires exactly once for every path that removes an entry from `pending`.
    public var onClosed: ((String, String) -> Void)?

    public init(ledger: DispatchLedger? = nil) {
        self.ledger = ledger
        if let ledger, let open = try? ledger.openDispatches() {
            pending = open.filter { !$0.value.isEmpty }
        }
    }

    public func record(sessionID: String, boardID: UUID? = nil, brief: String, token: String,
                       transcriptOffset: UInt64, at date: Date = Date()) {
        guard !sessionID.isEmpty else { return }
        let dispatch = PendingDispatch(brief: brief, token: token, dispatchedAt: date,
                                       transcriptOffset: transcriptOffset, boardID: boardID)
        // Ledger first: if the process dies between the lines, rehydration restores the record.
        persist { try $0.recordSent(dispatch.scope(sessionID: sessionID), dispatch: dispatch) }
        pending[sessionID, default: []].append(dispatch)
        onRecorded?(sessionID, dispatch)
    }

    /// For a failed send. Removes the most recent match.
    public func withdraw(sessionID: String, token: String) {
        guard var queue = pending[sessionID],
              let index = queue.lastIndex(where: { $0.token == token })
        else { return }
        let removed = queue.remove(at: index)
        pending[sessionID] = queue.isEmpty ? nil : queue
        persist { try $0.recordAbandoned(removed.scope(sessionID: sessionID), token: token, reason: "send failed") }
        onClosed?(sessionID, token)
    }

    /// For a successful dispatch with no Stop event (`codex exec`); `OutcomeCoordinator` writes the ledger row.
    /// Does not sweep older entries: in-order processing holds only for a Claude session's transcript.
    public func take(sessionID: String, token: String) -> PendingDispatch? {
        guard var queue = pending[sessionID],
              let index = queue.lastIndex(where: { $0.token == token })
        else { return nil }
        let removed = queue.remove(at: index)
        pending[sessionID] = queue.isEmpty ? nil : queue
        onClosed?(sessionID, token)
        return removed
    }

    public func pending(for sessionID: String) -> [PendingDispatch] {
        pending[sessionID] ?? []
    }

    /// Rehydrated dispatches fire no `onRecorded`; `SessionManager` seeds from this.
    public var openBySession: [String: [PendingDispatch]] { pending }

    private func persist(_ write: (DispatchLedger) throws -> Void) {
        guard let ledger else { return }
        do { try write(ledger) } catch { onLedgerError?(error.localizedDescription) }
    }

    public func isAwaiting(_ sessionID: String) -> Bool {
        !(pending[sessionID]?.isEmpty ?? true)
    }

    public var totalPending: Int { pending.values.reduce(0) { $0 + $1.count } }

    public func pendingCount(for sessionID: String) -> Int { pending[sessionID]?.count ?? 0 }

    @discardableResult
    public func clearAll() -> Int {
        let count = totalPending
        for (sessionID, queue) in pending {
            for entry in queue {
                persist { try $0.recordAbandoned(entry.scope(sessionID: sessionID), token: entry.token,
                                                 reason: "completion detection turned off") }
                onClosed?(sessionID, entry.token)
            }
        }
        pending.removeAll()
        unmatched.removeAll()
        return count
    }

    /// Use from the delivery path instead of `complete`: the spool has already deleted the event.
    /// `promptIDForToken` returns nil until the turn is in the transcript; nil keeps the brief pending.
    public func offer(_ event: StopEvent,
                      promptIDForToken: (String, String, UInt64) -> String?) -> Correlation? {
        if let matched = complete(event, promptIDForToken: promptIDForToken) {
            return Correlation(dispatch: matched, event: event)
        }
        guard isAwaiting(event.sessionID) else { return nil }
        unmatched.append((event, Date()))
        if unmatched.count > Self.maxUnmatched { unmatched.removeFirst(unmatched.count - Self.maxUnmatched) }
        return nil
    }

    /// Call whenever the transcript may have caught up.
    public func retryUnmatched(now: Date = Date(),
                               promptIDForToken: (String, String, UInt64) -> String?) -> [Correlation] {
        var completed: [Correlation] = []
        var keep: [(event: StopEvent, firstSeen: Date)] = []
        for entry in unmatched {
            if now.timeIntervalSince(entry.firstSeen) > Self.unmatchedRetryWindow { continue }  // expired
            if let matched = complete(entry.event, promptIDForToken: promptIDForToken) {
                completed.append(Correlation(dispatch: matched, event: entry.event))
            } else if isAwaiting(entry.event.sessionID) {
                keep.append(entry)
            }
        }
        unmatched = keep
        return completed
    }

    public var unmatchedCount: Int { unmatched.count }

    public func expirePending(now: Date = Date()) -> [PendingDispatch] {
        var expired: [PendingDispatch] = []
        for (session, queue) in pending {
            let kept = queue.filter { entry in
                if now.timeIntervalSince(entry.dispatchedAt) > Self.pendingExpiry {
                    expired.append(entry)
                    persist { try $0.recordAbandoned(entry.scope(sessionID: session), token: entry.token,
                                                     reason: "no completion within \(Int(Self.pendingExpiry / 60)) min") }
                    onClosed?(session, entry.token)
                    return false
                }
                return true
            }
            pending[session] = kept.isEmpty ? nil : kept
        }
        return expired
    }

    public func complete(_ event: StopEvent,
                         promptIDForToken: (String, String, UInt64) -> String?) -> PendingDispatch? {
        guard var queue = pending[event.sessionID], !queue.isEmpty else { return nil }
        guard !event.promptID.isEmpty else {
            sawEventWithoutPromptID = true
            return nil
        }

        for (index, candidate) in queue.enumerated() {
            guard let turnID = promptIDForToken(event.transcriptPath, candidate.token, candidate.transcriptOffset),
                  turnID == event.promptID
            else { continue }

            // Earlier entries are already processed (in-order turns); close them in the ledger or they reopen after relaunch.
            for skipped in queue[0..<index] {
                persist { try $0.recordAbandoned(skipped.scope(sessionID: event.sessionID), token: skipped.token,
                                                 reason: "superseded by a later turn in the same session") }
                onClosed?(event.sessionID, skipped.token)
            }
            onClosed?(event.sessionID, candidate.token)
            queue.removeSubrange(0...index)
            pending[event.sessionID] = queue.isEmpty ? nil : queue
            return candidate
        }
        return nil
    }
}
