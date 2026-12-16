import Foundation
import Synchronization

/// A walk keeps the camera from a new voice-turn island, but the island of a turn whose reply is read
/// still comes into view: the person reading is looking at the screen.
public enum TypedTurnIslands {
    static let keep: TimeInterval = 30 * 60

    private static let store = Mutex([String: Date]())

    public static func note(_ id: String) {
        let now = Date()
        store.withLock { entries in
            entries = entries.filter { now.timeIntervalSince($0.value) < keep }
            entries[id] = now
        }
    }

    public static func contains(_ id: String) -> Bool {
        store.withLock { $0[id] != nil }
    }
}
