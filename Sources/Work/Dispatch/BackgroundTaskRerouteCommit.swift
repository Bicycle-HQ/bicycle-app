import Foundation

/// Kept together so a duplicate launch can never authorize a stop.
public enum BackgroundTaskRerouteCommit {
    public struct Run: Sendable, Equatable {
        public let id: UUID
        public let isTerminal: Bool

        public init(id: UUID, isTerminal: Bool) {
            self.id = id
            self.isTerminal = isTerminal
        }
    }

    /// A completed run may be replayed only while it is still the latest run.
    public static func targetIsCurrent(
        selected: Run, current: Run?, latestRunID: UUID?
    ) -> Bool {
        guard let current, current.id == selected.id else { return false }
        if selected.isTerminal {
            return current.isTerminal && latestRunID == selected.id
        }
        return !current.isTerminal
    }

    /// A coordinator may return the old run when it refuses a duplicate; only a distinct, stored, live run counts.
    public static func createdRunID(
        selectedRunID: UUID, returnedRunID: UUID, scopedRuns: [Run]
    ) -> UUID? {
        guard returnedRunID != selectedRunID,
              let created = scopedRuns.first(where: { $0.id == returnedRunID }),
              !created.isTerminal else { return nil }
        return created.id
    }
}
