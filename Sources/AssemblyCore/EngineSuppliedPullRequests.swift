import Foundation
import Synchronization
import Base
import RuntimeCore

/// The pull requests the host read from the person's GitHub session, one entry per PR, so
/// `WebChangeMapBuilder` answers from them. Read off the main actor, so it locks.
public final class EngineSuppliedPullRequests: Sendable {
    private let entries = Mutex<[String: SuppliedPullRequest]>([:])

    public init() {}

    /// Keeps `pr`, replacing an earlier read of the same PR. True when the PR is new or its head
    /// moved.
    @discardableResult
    public func store(_ pr: SuppliedPullRequest) -> Bool {
        entries.withLock { entries in
            let earlier = entries[pr.key]
            entries[pr.key] = pr
            guard let earlier else { return true }
            if let head = pr.headSHA, let before = earlier.headSHA { return head != before }
            return pr.diffHash != earlier.diffHash
        }
    }

    /// The PR a ref names, if the host supplied it.
    public func pullRequest(for ref: PullRequestRef) -> SuppliedPullRequest? {
        entries.withLock { $0[ref.suppliedKey] }
    }
}
