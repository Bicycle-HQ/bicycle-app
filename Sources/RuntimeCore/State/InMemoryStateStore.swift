import Base
import Foundation
import Synchronization

// One `Mutex` over every shard, with no `await` inside; one fan-out actor delivers changes in `seq` order.

public typealias StateTransitionHandler<R: TransitionRequest> =
    @Sendable (_ request: R, _ key: StateKey, _ tx: any StateTransaction) throws(StateRefusal) -> Void

/// With none, the key is deleted.
public typealias StateExpiryHandler = @Sendable (_ key: StateKey, _ tx: any StateTransaction) throws(StateRefusal) -> Void

public final class InMemoryStateStore: StateStore, @unchecked Sendable {
    public static let ringCapacity = 4096
    /// Past this a subscriber gets `.resync`.
    public static let subscriberBuffer = 256

    final class Subscriber: @unchecked Sendable {
        let id: UInt64
        let pattern: KeyPattern
        let continuation: AsyncStream<StateChange>.Continuation
        // Touched only under the store lock or on the fan-out actor, never both at once.
        var lastDelivered: UInt64
        var needsResync = false
        init(id: UInt64, pattern: KeyPattern, continuation: AsyncStream<StateChange>.Continuation, lastDelivered: UInt64) {
            self.id = id
            self.pattern = pattern
            self.continuation = continuation
            self.lastDelivered = lastDelivered
        }
    }

    struct Storage {
        var shards: [StateKey.Scope: [StateKey: StateRecord]] = [:]
        var rings: [StateKey.Scope: [StateChange]] = [:]
        var lastTx: [StateKey: UInt64] = [:]
        var expiries: [StateKey: Date] = [:]
        var seq: UInt64 = 0
        var tx: UInt64 = 0
        var outbox: [StateChange] = []
        var drainedSeq: UInt64 = 0
        var subscribers: [UInt64: Subscriber] = [:]
        var nextSubscriber: UInt64 = 0
        var groupCursors: [String: UInt64] = [:]
    }

    let storage = Mutex(Storage())
    private let handlers = Mutex<[ObjectIdentifier: @Sendable (any TransitionRequest, StateKey, any StateTransaction) throws(StateRefusal) -> Void]>([:])
    private let expiryHandlers = Mutex<[StateEntityKind: StateExpiryHandler]>([:])
    let fanOut: StateFanOut
    private var ttl: StateTTLWheel?
    private let now: @Sendable () -> Date

    public init(journal: StateJournal? = StateJournal(), mirror: any StateMirror = NoStateMirror(),
                traces: Bool = true, now: @escaping @Sendable () -> Date = { Date() },
                expiryTick: Duration? = .milliseconds(100)) {
        self.now = now
        fanOut = StateFanOut(journal: journal, mirror: mirror, traces: traces)
        fanOut.store = self
        if let expiryTick { ttl = StateTTLWheel(store: self, tick: expiryTick) }
    }

    deinit { ttl?.stop() }

    // MARK: Registration

    /// A later registration of the same request type replaces the earlier one.
    public func register<R: TransitionRequest>(_ type: R.Type, _ handler: @escaping StateTransitionHandler<R>) {
        // Built outside `withLock`: the wasm32 compiler (6.4.2) crashes in SILGen on a typed-throws closure literal inside it.
        let wrapped: @Sendable (any TransitionRequest, StateKey, any StateTransaction) throws(StateRefusal) -> Void = {
            request, key, tx throws(StateRefusal) in
            guard let request = request as? R else { throw .unknownTransition(String(describing: R.self)) }
            try handler(request, key, tx)
        }
        handlers.withLock { $0[ObjectIdentifier(type)] = wrapped }
    }

    /// With none, an expired key is deleted.
    public func onExpiry(_ kind: StateEntityKind, _ handler: @escaping StateExpiryHandler) {
        expiryHandlers.withLock { $0[kind] = handler }
    }

    func handler(for request: any TransitionRequest)
        -> (@Sendable (any TransitionRequest, StateKey, any StateTransaction) throws(StateRefusal) -> Void)? {
        handlers.withLock { $0[ObjectIdentifier(type(of: request))] }
    }

    // MARK: Reads

    public func record(_ key: StateKey) -> StateRecord? {
        storage.withLock { $0.shards[key.scope]?[key] }
    }

    public func entity<E: StateEntity>(_ key: StateKey, as: E.Type) -> E? {
        if case let .entity(e)? = record(key)?.value { return e as? E }
        return nil
    }

    public func members(_ key: StateKey) -> Set<String> {
        if case let .set(s)? = record(key)?.value { return s }
        return []
    }

    public func snapshot(_ scope: StateKey.Scope) -> StateSnapshot {
        storage.withLock { StateSnapshot(scope: scope, seq: $0.seq, takenAt: now(), records: $0.shards[scope] ?? [:]) }
    }

    public var lastSeq: UInt64 { storage.withLock { $0.seq } }

    /// For tools and dumps; writers never call it.
    public func flush() { fanOut.flush() }

    public var scopes: [StateKey.Scope] { storage.withLock { Array($0.shards.keys) } }

    // MARK: Writes

    @discardableResult
    public func set(_ key: StateKey, _ value: StateValue, cause: Cause, ttl: TimeInterval?, writer: StateWriter) -> UInt64 {
        var version: UInt64 = 0
        _ = run(key.scope, cause: cause, writer: writer, watch: nil) { tx throws(StateRefusal) in
            tx.set(key, value, ttl: ttl, transition: nil)
            version = (tx as? StateTx)?.pendingVersion(key) ?? 0
        }
        return version
    }

    public func del(_ key: StateKey, cause: Cause, writer: StateWriter) {
        _ = run(key.scope, cause: cause, writer: writer, watch: nil) { tx throws(StateRefusal) in tx.del(key) }
    }

    @discardableResult
    public func apply(_ key: StateKey, _ request: any TransitionRequest, cause: Cause,
                      writer: StateWriter) -> Result<Void, StateRefusal> {
        run(key.scope, cause: cause, writer: writer, watch: nil) { tx throws(StateRefusal) in try tx.apply(key, request) }
    }

    @discardableResult
    public func multi(_ scope: StateKey.Scope, cause: Cause, writer: StateWriter,
                      _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal> {
        run(scope, cause: cause, writer: writer, watch: nil, body)
    }

    public func watch(_ keys: [StateKey]) -> WatchToken {
        storage.withLock { s in
            WatchToken(scope: keys.first?.scope ?? .app,
                       versions: Dictionary(uniqueKeysWithValues: keys.map { ($0, s.shards[$0.scope]?[$0]?.version ?? 0) }))
        }
    }

    @discardableResult
    public func exec(_ token: WatchToken, cause: Cause, writer: StateWriter,
                     _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal> {
        run(token.scope, cause: cause, writer: writer, watch: token, body)
    }

    private func run(_ scope: StateKey.Scope, cause: Cause, writer: StateWriter, watch: WatchToken?,
                     _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal> {
        let asked = uptimeNanoseconds()
        let result: Result<Void, StateRefusal> = storage.withLock { s in
            let entered = uptimeNanoseconds()
            s.tx += 1
            let tx = StateTx(store: self, scope: scope, cause: cause, records: s.shards[scope] ?? [:],
                             expiries: s.expiries, txID: s.tx)
            var refusal: StateRefusal?
            if let watch {
                for (key, watched) in watch.versions {
                    let current = s.shards[key.scope]?[key]?.version ?? 0
                    if current != watched {
                        refusal = .conflict(key, watched: watched, now: current)
                        break
                    }
                }
            }
            if refusal == nil {
                do throws(StateRefusal) { try body(tx) } catch { refusal = error }
            }
            let commitWall = now()
            let commitMono = uptimeNanoseconds()
            var changes: [StateChange]
            if let refusal {
                let key = Self.key(of: refusal) ?? StateKey(.index, scope, "tx")
                let current = s.shards[key.scope]?[key]
                s.seq += 1
                var change = StateChange(
                    seq: s.seq, tx: s.tx, txIndex: 1, txSize: 1, key: key,
                    kind: { if case .conflict = refusal { return .conflict } else { return .refused } }(),
                    // `to` repeats `from`, so the line never reads as a write.
                    transition: tx.lastTransition, from: current?.value.stateName ?? current?.value.summary,
                    to: current?.value.stateName ?? current?.value.summary, prevVersion: current?.version ?? 0, version: current?.version ?? 0, cause: cause,
                    commitMono: commitMono, commitWall: commitWall, writer: writer, lockWaitNs: entered - asked,
                    lockHoldNs: 0, expected: refusal.description, winningSeq: current?.seq,
                    winningTx: s.lastTx[key], fields: current?.value.fields ?? [:])
                change.lockHoldNs = uptimeNanoseconds() - entered
                changes = [change]
            } else {
                changes = tx.commit(into: &s, commitMono: commitMono, commitWall: commitWall, writer: writer,
                                    lockWaitNs: entered - asked)
                let held = uptimeNanoseconds() - entered
                for i in changes.indices { changes[i].lockHoldNs = held }
            }
            for change in changes {
                var ring = s.rings[change.key.scope] ?? []
                ring.append(change)
                if ring.count > Self.ringCapacity { ring.removeFirst(ring.count - Self.ringCapacity) }
                s.rings[change.key.scope] = ring
            }
            s.outbox.append(contentsOf: changes)
            if let last = changes.last { BicycleState.noteCommitted(last.seq) }
            return refusal.map { .failure($0) } ?? .success(())
        }
        fanOut.kick()
        return result
    }

    private static func key(of refusal: StateRefusal) -> StateKey? {
        switch refusal {
        case let .illegal(_, key, _, _), let .missing(key), let .ownerNotAlive(key), let .conflict(key, _, _),
             let .wrongType(key): key
        case .unknownTransition, .refused: nil
        }
    }

    // MARK: Expiry

    func expireDue() {
        let due: [StateKey] = storage.withLock { s in
            let at = now()
            return s.expiries.filter { $0.value <= at }.map(\.key)
        }
        for key in due {
            let handler = expiryHandlers.withLock { $0[key.entity] }
            _ = run(key.scope, cause: .ttl, writer: StateWriter(), watch: nil) { tx throws(StateRefusal) in
                guard let tx = tx as? StateTx else { return }
                tx.markExpired(key)
                if let handler { try handler(key, tx) } else { tx.del(key) }
            }
        }
    }

    // MARK: Streams

    public func subscribe(_ pattern: KeyPattern, from seq: UInt64?) -> AsyncStream<StateChange> {
        let (stream, continuation) = AsyncStream<StateChange>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.subscriberBuffer))
        let id: UInt64 = storage.withLock { s in
            s.nextSubscriber += 1
            let start = seq ?? s.drainedSeq
            // Replayed under the lock so no later delivery can overtake it.
            if let seq {
                let replay = s.rings.values.joined()
                    .filter { $0.seq > seq && $0.seq <= s.drainedSeq && pattern.matches($0.key) }
                    .sorted { $0.seq < $1.seq }
                for change in replay { continuation.yield(change) }
            }
            let sub = Subscriber(id: s.nextSubscriber, pattern: pattern, continuation: continuation,
                                 lastDelivered: max(start, s.drainedSeq))
            s.subscribers[sub.id] = sub
            return sub.id
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.storage.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    public func changes(_ scope: StateKey.Scope, after seq: UInt64) -> [StateChange] {
        storage.withLock { ($0.rings[scope] ?? []).filter { $0.seq > seq } }
    }

    public func allChanges(after seq: UInt64 = 0) -> [StateChange] {
        storage.withLock { $0.rings.values.joined().filter { $0.seq > seq }.sorted { $0.seq < $1.seq } }
    }

    public func group(_ name: String, pattern: KeyPattern) -> any StateConsumerGroup {
        StateGroup(store: self, name: name, pattern: pattern)
    }

    func cursor(of group: String) -> UInt64 { storage.withLock { $0.groupCursors[group] ?? 0 } }
    func setCursor(of group: String, to seq: UInt64) {
        storage.withLock { $0.groupCursors[group] = max($0.groupCursors[group] ?? 0, seq) }
    }

    func drainOutbox() -> ([StateChange], [Subscriber]) {
        storage.withLock { s in
            let out = s.outbox
            s.outbox = []
            if let last = out.last { s.drainedSeq = last.seq }
            return (out, Array(s.subscribers.values))
        }
    }
}

// MARK: - Transaction

/// Lives only inside the lock.
final class StateTx: StateTransaction {
    struct Pending {
        var key: StateKey
        var kind: StateChange.Kind
        var transition: String?
        var before: StateRecord?
        var after: StateValue?
        var ttl: TimeInterval??
    }

    unowned let store: InMemoryStateStore
    let scope: StateKey.Scope
    let cause: Cause
    let txID: UInt64
    private var records: [StateKey: StateRecord]
    private let originals: [StateKey: StateRecord]
    private var expiries: [StateKey: Date]
    private var pending: [Pending] = []
    private var transitionStack: [String] = []
    private var expiredKeys: Set<StateKey> = []
    private(set) var lastTransition: String?

    init(store: InMemoryStateStore, scope: StateKey.Scope, cause: Cause, records: [StateKey: StateRecord],
         expiries: [StateKey: Date], txID: UInt64) {
        self.store = store
        self.scope = scope
        self.cause = cause
        self.records = records
        originals = records
        self.expiries = expiries
        self.txID = txID
    }

    func record(_ key: StateKey) -> StateRecord? { records[key] }
    func value(_ key: StateKey) -> StateValue? { records[key]?.value }
    func entity<E: StateEntity>(_ key: StateKey, as: E.Type) -> E? {
        if case let .entity(e)? = records[key]?.value { return e as? E }
        return nil
    }
    func members(_ key: StateKey) -> Set<String> {
        if case let .set(s)? = records[key]?.value { return s }
        return []
    }

    func pendingVersion(_ key: StateKey) -> UInt64 { records[key]?.version ?? 0 }

    func set(_ key: StateKey, _ value: StateValue, ttl: TimeInterval?, transition: String?) {
        precondition(key.scope == scope, "a transaction writes one scope: \(key) is not in \(scope)")
        let before = records[key]
        if let before, before.value.isSame(as: value), ttl == nil { return }
        let name = transition ?? transitionStack.last
        records[key] = StateRecord(value: value, version: (before?.version ?? 0) + 1, seq: 0, cause: cause,
                                   updatedAt: Date(), expireAt: before?.expireAt)
        let kind: StateChange.Kind = expiredKeys.contains(key) ? .expired : (name == nil ? .set : .transition)
        pending.append(Pending(key: key, kind: kind, transition: name, before: before, after: value,
                               ttl: ttl.map { .some($0) }))
        if let ttl { expire(key, after: ttl) }
    }

    func del(_ key: StateKey) {
        guard let before = records.removeValue(forKey: key) else { return }
        expiries[key] = nil
        pending.append(Pending(key: key, kind: expiredKeys.contains(key) ? .expired : .del,
                               transition: transitionStack.last, before: before, after: nil, ttl: nil))
    }

    func sadd(_ key: StateKey, _ member: String) {
        var s = members(key)
        guard s.insert(member).inserted else { return }
        set(key, .set(s), ttl: nil, transition: nil)
    }

    func srem(_ key: StateKey, _ member: String) {
        var s = members(key)
        guard s.remove(member) != nil else { return }
        if s.isEmpty { del(key) } else { set(key, .set(s), ttl: nil, transition: nil) }
    }

    func rpush(_ key: StateKey, _ item: String) {
        var list: [String] = []
        if case let .list(l)? = records[key]?.value { list = l }
        list.append(item)
        set(key, .list(list), ttl: nil, transition: nil)
    }

    func lpop(_ key: StateKey) -> String? {
        guard case var .list(list)? = records[key]?.value, !list.isEmpty else { return nil }
        let first = list.removeFirst()
        if list.isEmpty { del(key) } else { set(key, .list(list), ttl: nil, transition: nil) }
        return first
    }

    func expire(_ key: StateKey, after: TimeInterval?) {
        guard records[key] != nil else { return }
        let at = after.map { Date().addingTimeInterval($0) }
        expiries[key] = at
        records[key]?.expireAt = at
    }

    func markExpired(_ key: StateKey) {
        expiredKeys.insert(key)
        expiries[key] = nil
        records[key]?.expireAt = nil
        records[key]?.expired = true
    }

    func apply(_ key: StateKey, _ request: any TransitionRequest) throws(StateRefusal) {
        guard let handler = store.handler(for: request) else { throw .unknownTransition(request.name) }
        transitionStack.append(request.name)
        lastTransition = request.name
        defer { transitionStack.removeLast() }
        try handler(request, key, self)
    }

    func commit(into s: inout InMemoryStateStore.Storage, commitMono: UInt64, commitWall: Date, writer: StateWriter,
                lockWaitNs: UInt64) -> [StateChange] {
        // Collapse writes to one key into one change: the first `before`, the last `after`.
        var order: [StateKey] = []
        var merged: [StateKey: Pending] = [:]
        for p in pending {
            if var existing = merged[p.key] {
                existing.after = p.after
                existing.transition = p.transition ?? existing.transition
                if p.kind == .del || p.kind == .expired || existing.kind == .set { existing.kind = p.kind }
                merged[p.key] = existing
            } else {
                order.append(p.key)
                merged[p.key] = p
            }
        }
        var changes: [StateChange] = []
        let size = order.count
        for (index, key) in order.enumerated() {
            guard let p = merged[key] else { continue }
            let before = originals[key]
            if let after = p.after, let before, before.value.isSame(as: after), !expiredKeys.contains(key) { continue }
            s.seq += 1
            let prev = before?.version ?? 0
            var record = records[key]
            if record != nil {
                record!.version = prev + 1
                record!.seq = s.seq
                s.shards[scope, default: [:]][key] = record
            } else {
                s.shards[scope]?[key] = nil
            }
            s.lastTx[key] = txID
            changes.append(StateChange(
                seq: s.seq, tx: txID, txIndex: index + 1, txSize: size, key: key, kind: p.kind,
                transition: p.transition, from: before.map { $0.value.stateName ?? $0.value.summary },
                to: record.map { $0.value.stateName ?? $0.value.summary }, prevVersion: prev,
                version: record?.version ?? prev, cause: cause, commitMono: commitMono, commitWall: commitWall,
                writer: writer, lockWaitNs: lockWaitNs, lockHoldNs: 0, fields: record?.value.fields ?? [:]))
        }
        for (key, at) in expiries where key.scope == scope { s.expiries[key] = at }
        for key in s.expiries.keys where key.scope == scope && expiries[key] == nil { s.expiries[key] = nil }
        if s.shards[scope]?.isEmpty == true { s.shards[scope] = nil }
        for i in changes.indices {
            changes[i].txIndex = i + 1
            changes[i].txSize = changes.count
        }
        return changes
    }
}

// MARK: - Consumer group

final class StateGroup: StateConsumerGroup, @unchecked Sendable {
    let name: String
    let pattern: KeyPattern
    private weak var store: InMemoryStateStore?

    init(store: InMemoryStateStore, name: String, pattern: KeyPattern) {
        self.store = store
        self.name = name
        self.pattern = pattern
    }

    var cursor: UInt64 { store?.cursor(of: name) ?? 0 }

    func ack(_ seq: UInt64) { store?.setCursor(of: name, to: seq) }

    func changes() -> AsyncStream<StateChange> {
        guard let store else { return AsyncStream { $0.finish() } }
        let from = cursor
        let source = store.subscribe(pattern, from: from)
        let name = self.name
        return AsyncStream { continuation in
            let task = Task {
                var last = from
                for await change in source {
                    let lagMs = Double(uptimeNanoseconds() &- change.commitMono) / 1_000_000
                    if change.kind == .resync {
                        Trace.line("state deliver group=\(name) RESYNC after seq=\(last): buffer overflowed, re-read the snapshot",
                                   channel: .state)
                    } else {
                        Trace.line("state deliver group=\(name) seq=\(change.seq) key=\(change.key) lagMs="
                                   + String(format: "%.1f", lagMs) + " cursor=\(last)→\(change.seq)", channel: .state)
                        last = change.seq
                    }
                    continuation.yield(change)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - TTL wheel

final class StateTTLWheel: @unchecked Sendable {
    private var task: Task<Void, Never>?

    init(store: InMemoryStateStore, tick: Duration) {
        task = Task.detached(priority: .utility) { [weak store] in
            while !Task.isCancelled {
                try? await sleepWithoutStalling(for: tick)
                guard let store else { return }
                store.expireDue()
            }
        }
    }

    func stop() { task?.cancel() }
}
