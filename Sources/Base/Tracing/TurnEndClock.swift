import Foundation
import Synchronization

/// Time from the end of the person's turn to the first walk step, so the walk can be held to its 20 s budget.
public enum TurnEndClock {
    private static let last = Mutex<Date?>(nil)

    /// When the final words were read.
    public static func mark(_ date: Date = Date()) {
        last.withLock { $0 = date }
    }

    /// Nil when no end was marked.
    public static func msSinceTurnEnd(_ now: Date = Date()) -> Int? {
        last.withLock { $0 }.map { Int(now.timeIntervalSince($0) * 1000) }
    }
}
