import Base
#if !os(WASI)
import Dispatch
#endif
import Foundation
import Synchronization

/// Writers only append to the outbox under the store lock; everything slow happens here.
public final class StateFanOut: @unchecked Sendable {
    weak var store: InMemoryStateStore?
    private let journal: StateJournal?
    private let mirror: any StateMirror
    private let traces: Bool
    /// One serial queue: deliveries never interleave.
    #if !os(WASI)
    private let queue = DispatchQueue(label: "bicycle.state.fanout", qos: .utility)
    #endif
    private let scheduled = Atomic<Bool>(false)
    private var lastDelivered: UInt64 = 0
    private var lastDump: Date = .distantPast

    init(journal: StateJournal?, mirror: any StateMirror, traces: Bool) {
        self.journal = journal
        self.mirror = mirror
        self.traces = traces
    }

    func kick() {
        guard scheduled.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged
        else { return }
        #if os(WASI)
        // WASI has no Dispatch queues; a task drains as the serial queue did.
        Task { [weak self] in self?.drain() }
        #else
        queue.async { [weak self] in self?.drain() }
        #endif
    }

    /// Synchronous, for tools and tests that need the journal written before they read it.
    public func flush() {
        #if os(WASI)
        drain()
        #else
        queue.sync { drain() }
        #endif
    }

    private func drain() {
        scheduled.store(false, ordering: .releasing)
        guard let store else { return }
        while true {
            let (changes, subscribers) = store.drainOutbox()
            if changes.isEmpty { return }
            for change in changes { deliver(change, to: subscribers, store: store) }
        }
    }

    private func deliver(_ change: StateChange, to subscribers: [InMemoryStateStore.Subscriber], store: InMemoryStateStore) {
        let loggedMono = uptimeNanoseconds()
        if lastDelivered != 0, change.seq != lastDelivered + 1 {
            // Cannot happen with one outbox appended under the lock.
            Trace.line("state ORDER gap: delivered seq=\(lastDelivered) then seq=\(change.seq)", channel: .state)
        }
        lastDelivered = max(lastDelivered, change.seq)
        for sub in subscribers where change.seq > sub.lastDelivered && sub.pattern.matches(change.key) {
            if sub.needsResync {
                var resync = change
                resync.kind = .resync
                if case .enqueued = sub.continuation.yield(resync) { sub.needsResync = false }
            }
            if case .dropped = sub.continuation.yield(change) {
                sub.needsResync = true
                Trace.line("state subscriber=\(sub.id) pattern=\(sub.pattern) overflowed at seq=\(change.seq); resync owed",
                           channel: .state)
            }
            sub.lastDelivered = change.seq
        }
        let logDelayMs = Double(loggedMono &- change.commitMono) / 1_000_000
        if traces {
            Trace.line(change.traceLine + " logDelayMs=" + String(format: "%.1f", logDelayMs), channel: .state)
        }
        journal?.append(change, loggedMono: loggedMono)
        mirror.publish(change)
        #if DEBUG
        if change.kind == .refused || change.kind == .conflict, Date().timeIntervalSince(lastDump) > 10 {
            lastDump = Date()
            StateDump.write(store: store, scope: change.key.scope, reason: "\(change.kind.rawValue) seq=\(change.seq)")
        }
        #endif
    }
}

public protocol StateMirror: Sendable {
    func publish(_ change: StateChange)
}

public struct NoStateMirror: StateMirror {
    public init() {}
    public func publish(_ change: StateChange) {}
}
