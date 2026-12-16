import Foundation
import Synchronization

// Rules for writers:
// 1. A snapshot may be cached for one decision, never across an `await`.
// 2. Every state change goes through a named transition; raw `set` is for non-state fields.
// 3. Anything owned has exactly one owner field.
// 4. Signals are written on edges only, by the processor that owns them.
// 5. Owned questions never expire on their own; owners do.
// 6. Nothing awaits while the store lock is held.
// 7. Reactors hold no state and re-enter only through the turn port or an `EventSink`, never by pushing frames.

/// Its rules are registered with the store in Runtime.
public protocol TransitionRequest: Sendable {
    /// e.g. `q.claim`, `run.end`.
    var name: String { get }
}

/// Runs under the store lock; reads see the transaction's own writes. Nothing here may await.
public protocol StateTransaction: AnyObject {
    var scope: StateKey.Scope { get }
    var cause: Cause { get }
    func record(_ key: StateKey) -> StateRecord?
    func value(_ key: StateKey) -> StateValue?
    func entity<E: StateEntity>(_ key: StateKey, as: E.Type) -> E?
    func members(_ key: StateKey) -> Set<String>
    func set(_ key: StateKey, _ value: StateValue, ttl: TimeInterval?, transition: String?)
    func del(_ key: StateKey)
    func sadd(_ key: StateKey, _ member: String)
    func srem(_ key: StateKey, _ member: String)
    func rpush(_ key: StateKey, _ item: String)
    func lpop(_ key: StateKey) -> String?
    func expire(_ key: StateKey, after: TimeInterval?)
    func apply(_ key: StateKey, _ request: any TransitionRequest) throws(StateRefusal)
}

extension StateTransaction {
    public func entity<E: StateEntity>(_ key: StateKey) -> E? { entity(key, as: E.self) }
    public func set(_ key: StateKey, _ entity: any StateEntity, ttl: TimeInterval? = nil, transition: String? = nil) {
        set(key, .entity(entity), ttl: ttl, transition: transition)
    }
}

public struct WatchToken: Sendable {
    public let scope: StateKey.Scope
    public let versions: [StateKey: UInt64]
    public init(scope: StateKey.Scope, versions: [StateKey: UInt64]) {
        self.scope = scope
        self.versions = versions
    }
}

/// The store keeps the cursor, so a restarted reader resumes where it acknowledged.
public protocol StateConsumerGroup: Sendable {
    var name: String { get }
    func changes() -> AsyncStream<StateChange>
    func ack(_ seq: UInt64)
    var cursor: UInt64 { get }
}

public protocol StateStore: Sendable {
    // Reads
    func record(_ key: StateKey) -> StateRecord?
    func entity<E: StateEntity>(_ key: StateKey, as: E.Type) -> E?
    func members(_ key: StateKey) -> Set<String>
    func snapshot(_ scope: StateKey.Scope) -> StateSnapshot
    /// The highest committed sequence number.
    var lastSeq: UInt64 { get }

    // Writes, each its own transaction
    @discardableResult
    func set(_ key: StateKey, _ value: StateValue, cause: Cause, ttl: TimeInterval?, writer: StateWriter) -> UInt64
    func del(_ key: StateKey, cause: Cause, writer: StateWriter)
    @discardableResult
    func apply(_ key: StateKey, _ request: any TransitionRequest, cause: Cause,
               writer: StateWriter) -> Result<Void, StateRefusal>

    // Transactions
    @discardableResult
    func multi(_ scope: StateKey.Scope, cause: Cause, writer: StateWriter,
               _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal>
    func watch(_ keys: [StateKey]) -> WatchToken
    @discardableResult
    func exec(_ token: WatchToken, cause: Cause, writer: StateWriter,
              _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal>

    // Pub/sub and streams
    /// Replays matching changes after `seq`, then live ones, never twice. Subscribe from the `seq` you read.
    func subscribe(_ pattern: KeyPattern, from seq: UInt64?) -> AsyncStream<StateChange>
    func changes(_ scope: StateKey.Scope, after seq: UInt64) -> [StateChange]
    func group(_ name: String, pattern: KeyPattern) -> any StateConsumerGroup
}

extension StateStore {
    public func entity<E: StateEntity>(_ key: StateKey) -> E? { entity(key, as: E.self) }

    @discardableResult
    public func set(_ key: StateKey, _ entity: any StateEntity, cause: Cause, ttl: TimeInterval? = nil,
                    file: String = #fileID, line: Int = #line) -> UInt64 {
        set(key, .entity(entity), cause: cause, ttl: ttl, writer: StateWriter(file: file, line: line))
    }

    @discardableResult
    public func set(_ key: StateKey, _ value: StateValue, cause: Cause, ttl: TimeInterval? = nil,
                    file: String = #fileID, line: Int = #line) -> UInt64 {
        set(key, value, cause: cause, ttl: ttl, writer: StateWriter(file: file, line: line))
    }

    public func del(_ key: StateKey, cause: Cause, file: String = #fileID, line: Int = #line) {
        del(key, cause: cause, writer: StateWriter(file: file, line: line))
    }

    @discardableResult
    public func apply(_ key: StateKey, _ request: any TransitionRequest, cause: Cause,
                      file: String = #fileID, line: Int = #line) -> Result<Void, StateRefusal> {
        apply(key, request, cause: cause, writer: StateWriter(file: file, line: line))
    }

    @discardableResult
    public func multi(_ scope: StateKey.Scope, cause: Cause, file: String = #fileID, line: Int = #line,
                      _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal> {
        multi(scope, cause: cause, writer: StateWriter(file: file, line: line), body)
    }

    @discardableResult
    public func exec(_ token: WatchToken, cause: Cause, file: String = #fileID, line: Int = #line,
                     _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal> {
        exec(token, cause: cause, writer: StateWriter(file: file, line: line), body)
    }

    public func subscribe(_ pattern: KeyPattern) -> AsyncStream<StateChange> { subscribe(pattern, from: nil) }
}

/// Before `install`, a store that keeps nothing, so tests and tools still run.
public enum BicycleState {
    private static let installed = Mutex<any StateStore>(NullStateStore())
    /// Read without the lock; trace sinks stamp every line with it so logs can be ordered against store changes.
    private static let lastCommitted = Atomic<UInt64>(0)

    public static var shared: any StateStore { installed.withLock { $0 } }

    public static func install(_ store: any StateStore) {
        installed.withLock { $0 = store }
        Trace.line("state store installed type=\(type(of: store))")
    }

    public static var lastSeq: UInt64 { lastCommitted.load(ordering: .relaxed) }

    /// Called under the store lock.
    public static func noteCommitted(_ seq: UInt64) {
        lastCommitted.store(seq, ordering: .relaxed)
    }
}

public struct NullStateStore: StateStore {
    public init() {}
    public func record(_ key: StateKey) -> StateRecord? { nil }
    public func entity<E: StateEntity>(_ key: StateKey, as: E.Type) -> E? { nil }
    public func members(_ key: StateKey) -> Set<String> { [] }
    public func snapshot(_ scope: StateKey.Scope) -> StateSnapshot {
        StateSnapshot(scope: scope, seq: 0, takenAt: Date(), records: [:])
    }
    public var lastSeq: UInt64 { 0 }
    public func set(_ key: StateKey, _ value: StateValue, cause: Cause, ttl: TimeInterval?, writer: StateWriter) -> UInt64 { 0 }
    public func del(_ key: StateKey, cause: Cause, writer: StateWriter) {}
    public func apply(_ key: StateKey, _ request: any TransitionRequest, cause: Cause,
                      writer: StateWriter) -> Result<Void, StateRefusal> { .success(()) }
    public func multi(_ scope: StateKey.Scope, cause: Cause, writer: StateWriter,
                      _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal> { .success(()) }
    public func watch(_ keys: [StateKey]) -> WatchToken { WatchToken(scope: keys.first?.scope ?? .app, versions: [:]) }
    public func exec(_ token: WatchToken, cause: Cause, writer: StateWriter,
                     _ body: (any StateTransaction) throws(StateRefusal) -> Void) -> Result<Void, StateRefusal> { .success(()) }
    public func subscribe(_ pattern: KeyPattern, from seq: UInt64?) -> AsyncStream<StateChange> {
        AsyncStream { $0.finish() }
    }
    public func changes(_ scope: StateKey.Scope, after seq: UInt64) -> [StateChange] { [] }
    public func group(_ name: String, pattern: KeyPattern) -> any StateConsumerGroup { NullGroup(name: name) }

    private struct NullGroup: StateConsumerGroup {
        let name: String
        func changes() -> AsyncStream<StateChange> { AsyncStream { $0.finish() } }
        func ack(_ seq: UInt64) {}
        var cursor: UInt64 { 0 }
    }
}
