import Foundation
import Synchronization

/// The board's run coordinator owns whether a run still works; skills keep only run ids and read it here.
public enum LiveRuns {
    private static let live = Mutex<Set<UUID>>([])

    /// Written only by `LookupCoordinator`, whenever its runs change.
    public static func publish(_ ids: Set<UUID>) { live.withLock { $0 = ids } }

    public static func isLive(_ id: UUID) -> Bool { live.withLock { $0.contains(id) } }
}
