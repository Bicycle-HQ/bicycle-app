import Foundation
import Base

/// Batches user canvas edits into one delivery per pause; only `.user` objects, so the model never
/// hears its own hand. Last snapshot wins. Flushes on a 600 ms quiet window or `flushNow`.
public actor DeltaCoalescer {
    public typealias Sink = @Sendable ([Delta]) -> Void

    /// A deletion carries the object as it last existed: the only way to say which thing went away.
    public enum Delta: Sendable, Equatable {
        case changed(CanvasObject)
        case deleted(CanvasObject)

        public var object: CanvasObject {
            switch self {
            case let .changed(object), let .deleted(object): object
            }
        }

        public var id: String { object.id }
    }

    public enum FlushReason: Sendable, Equatable {
        case quietWindow
        case turnBoundary
        case bargeIn
    }

    public static let quietWindow: TimeInterval = 0.6

    private let clock: DeltaCoalescerClock
    private let sink: Sink

    /// First-touch order; a `Set` would lose it.
    private var pendingOrder: [String] = []
    private var pendingSnapshots: [String: Delta] = [:]

    public init(clock: DeltaCoalescerClock = SystemClock(), sink: @escaping Sink) {
        self.clock = clock
        self.sink = sink
    }

    /// Model-authored changes are dropped before they can join the batch or reset the quiet window.
    public func ingest(_ change: CanvasObject) async {
        guard change.author == .user else { return }
        await accept(.changed(change))
    }

    /// Not filtered on author: erasing something the model drew is still the person's edit, so the
    /// tombstone is re-attributed to `.user`.
    public func ingestDeletion(_ object: CanvasObject) async {
        var tombstone = object
        tombstone.author = .user
        await accept(.deleted(tombstone))
    }

    private func accept(_ delta: Delta) async {
        if pendingSnapshots[delta.id] == nil {
            pendingOrder.append(delta.id)
        }
        pendingSnapshots[delta.id] = delta

        // `scheduleFlush` supersedes the previous one, so every ingest re-arms the same window.
        let deadline = await clock.now() + Self.quietWindow
        await clock.scheduleFlush(deadline: deadline) { [weak self] in
            await self?.flushNow(reason: .quietWindow)
        }
    }

    /// An empty batch never calls the sink. Timer and caller flushes share this method so they
    /// merge and order identically.
    @discardableResult
    public func flushNow(reason: FlushReason) async -> [Delta] {
        guard !pendingOrder.isEmpty else { return [] }
        let batch = pendingOrder.compactMap { pendingSnapshots[$0] }
        pendingOrder.removeAll()
        pendingSnapshots.removeAll()
        sink(batch)
        return batch
    }
}

// MARK: - Timing seam

/// Injectable so tests fire the trailing flush deterministically instead of sleeping (timing tests flake under load).
public protocol DeltaCoalescerClock: Sendable {
    /// Only compared to values from the same clock; no particular epoch.
    func now() async -> TimeInterval

    /// Supersedes any previously scheduled flush: at most one pending per clock.
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async
}

/// `scheduleFlush` returns once the timer task is spawned, so a flood of drags never blocks.
public final class SystemClock: DeltaCoalescerClock, @unchecked Sendable {
    private let lock = NSLock()
    private var pendingTask: Task<Void, Never>?

    public init() {}

    public func now() async -> TimeInterval {
        Date().timeIntervalSinceReferenceDate
    }

    public func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {
        let delay = max(0, deadline - Date().timeIntervalSinceReferenceDate)
        let task = Task {
            try? await sleepWithoutStalling(seconds: delay)
            guard !Task.isCancelled else { return }
            await action()
        }
        // `NSLock` is unavailable directly in `async` bodies; `replacePendingTask` is synchronous.
        replacePendingTask(with: task)?.cancel()
    }

    private func replacePendingTask(with new: Task<Void, Never>?) -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        let old = pendingTask
        pendingTask = new
        return old
    }
}
