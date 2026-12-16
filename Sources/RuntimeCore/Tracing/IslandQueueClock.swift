import Base
import Foundation

/// Logs each island step's wait since the previous one, as `[canvas] island queue op=… step=… waited=…ms total=…ms reason=…`.
public enum IslandQueueClock {
    private struct Entry {
        let started: Date
        var last: Date
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [UUID: Entry] = [:]
    private static let kept = 16

    public static func start(_ op: UUID) {
        let now = Date()
        lock.lock()
        if entries.count >= kept, let oldest = entries.min(by: { $0.value.started < $1.value.started })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[op] = Entry(started: now, last: now)
        lock.unlock()
    }

    /// Logs nothing for an op whose clock never started; `end` drops the clock.
    public static func mark(_ op: UUID?, step: String, reason: String, end: Bool = false) {
        guard let op else { return }
        let now = Date()
        lock.lock()
        guard let entry = entries[op] else { lock.unlock(); return }
        if end { entries.removeValue(forKey: op) } else { entries[op]?.last = now }
        lock.unlock()
        let waited = Int(now.timeIntervalSince(entry.last) * 1000)
        let total = Int(now.timeIntervalSince(entry.started) * 1000)
        Trace.line("island queue op=\(op.uuidString.prefix(8)) step=\(step) waited=\(waited)ms "
                             + "total=\(total)ms reason=\(reason)")
    }
}
