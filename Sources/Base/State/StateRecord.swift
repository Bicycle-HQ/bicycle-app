import Foundation

/// Values stay typed in memory; `fields` is only how they are written down.
public protocol StateEntity: Sendable {
    static var kind: StateEntityKind { get }
    /// As logs write it (`owned`, `speaking`).
    var stateName: String { get }
    var fields: [String: String] { get }
    /// A write of an equal value bumps no version and logs nothing.
    func isSame(as other: any StateEntity) -> Bool
}

extension StateEntity where Self: Equatable {
    public func isSame(as other: any StateEntity) -> Bool { (other as? Self) == self }
}

public enum StateValue: Sendable {
    case entity(any StateEntity)
    case string(String)
    case set(Set<String>)
    case list([String])
    case zset([String: Double])

    public var stateName: String? {
        switch self {
        case let .entity(e): e.stateName
        case .string, .set, .list, .zset: nil
        }
    }

    public var summary: String {
        switch self {
        case let .entity(e): e.stateName
        case let .string(s): s.count > 60 ? String(s.prefix(60)) + "…" : s
        case let .set(s): "set(\(s.count))"
        case let .list(l): "list(\(l.count))"
        case let .zset(z): "zset(\(z.count))"
        }
    }

    public func isSame(as other: StateValue) -> Bool {
        switch (self, other) {
        case let (.entity(a), .entity(b)): a.isSame(as: b)
        case let (.string(a), .string(b)): a == b
        case let (.set(a), .set(b)): a == b
        case let (.list(a), .list(b)): a == b
        case let (.zset(a), .zset(b)): a == b
        default: false
        }
    }

    public var fields: [String: String] {
        switch self {
        case let .entity(e): e.fields.merging(["state": e.stateName]) { a, _ in a }
        case let .string(s): ["value": s]
        case let .set(s): ["members": s.sorted().joined(separator: ",")]
        case let .list(l): ["items": l.joined(separator: ",")]
        case let .zset(z): ["members": z.sorted { $0.value < $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")]
        }
    }
}

/// Every change is logged with its cause, so a line says why it happened.
public struct Cause: Sendable, Hashable, Codable, CustomStringConvertible {
    public enum Kind: String, Sendable, Hashable, Codable {
        case turn, run, processor, reactor, ttl, app
    }
    public var kind: Kind
    public var id: String
    /// The change that led to this one; logs walk these back to the first cause.
    public var causedBySeq: UInt64?
    /// A write from an interrupted turn carries an older epoch than the interrupt.
    public var epoch: Int?

    public init(_ kind: Kind, _ id: String, causedBySeq: UInt64? = nil, epoch: Int? = nil) {
        self.kind = kind
        self.id = id
        self.causedBySeq = causedBySeq
        self.epoch = epoch
    }

    public static func turn(_ op: UUID, epoch: Int? = nil) -> Cause { Cause(.turn, StateKey.short(op), epoch: epoch) }
    public static func run(_ id: UUID) -> Cause { Cause(.run, StateKey.short(id)) }
    public static func processor(_ name: String, epoch: Int? = nil) -> Cause { Cause(.processor, name, epoch: epoch) }
    public static func reactor(_ name: String, after seq: UInt64) -> Cause { Cause(.reactor, name, causedBySeq: seq) }
    public static let ttl = Cause(.ttl, "expire")
    public static let app = Cause(.app, "app")

    public var description: String { "\(kind.rawValue):\(id)" }
}

/// Captured by default arguments so it costs no stack walk.
public struct StateWriter: Sendable, Hashable, Codable, CustomStringConvertible {
    public var file: String
    public var line: Int
    public var mainThread: Bool

    public init(file: String = #fileID, line: Int = #line) {
        self.file = file
        self.line = line
        mainThread = Thread.isMainThread
    }

    public var description: String { "\(file):\(line)\(mainThread ? " main" : "")" }
}

public struct StateRecord: Sendable {
    public var value: StateValue
    /// Per key, from 1; bumped only when the value changes.
    public var version: UInt64
    public var seq: UInt64
    public var cause: Cause
    public var updatedAt: Date
    public var expireAt: Date?
    /// The key expired but its entity kept the record (a timed-out run stays readable).
    public var expired: Bool

    public init(value: StateValue, version: UInt64, seq: UInt64, cause: Cause, updatedAt: Date,
                expireAt: Date? = nil, expired: Bool = false) {
        self.value = value
        self.version = version
        self.seq = seq
        self.cause = cause
        self.updatedAt = updatedAt
        self.expireAt = expireAt
        self.expired = expired
    }
}

public struct StateChange: Sendable, Codable {
    public enum Kind: String, Sendable, Codable {
        case set, del, transition, refused, conflict, expired, resync
    }

    /// Global commit order, assigned under the store lock. Sort by this, never by timestamps.
    public var seq: UInt64
    /// Every change of one `multi` shares it.
    public var tx: UInt64
    /// From 1.
    public var txIndex: Int
    public var txSize: Int
    public var key: StateKey
    public var kind: Kind
    public var transition: String?
    public var from: String?
    public var to: String?
    /// A reader that last saw a version other than `prevVersion` missed a change or read out of order.
    public var prevVersion: UInt64
    public var version: UInt64
    public var cause: Cause
    /// Monotonic nanoseconds and wall time, taken under the lock.
    public var commitMono: UInt64
    public var commitWall: Date
    public var writer: StateWriter
    public var lockWaitNs: UInt64
    public var lockHoldNs: UInt64
    public var expected: String?
    public var winningSeq: UInt64?
    public var winningTx: UInt64?
    /// Empty for a delete.
    public var fields: [String: String]

    public init(seq: UInt64, tx: UInt64, txIndex: Int, txSize: Int, key: StateKey, kind: Kind,
                transition: String?, from: String?, to: String?, prevVersion: UInt64, version: UInt64,
                cause: Cause, commitMono: UInt64, commitWall: Date, writer: StateWriter,
                lockWaitNs: UInt64, lockHoldNs: UInt64, expected: String? = nil,
                winningSeq: UInt64? = nil, winningTx: UInt64? = nil, fields: [String: String] = [:]) {
        self.seq = seq
        self.tx = tx
        self.txIndex = txIndex
        self.txSize = txSize
        self.key = key
        self.kind = kind
        self.transition = transition
        self.from = from
        self.to = to
        self.prevVersion = prevVersion
        self.version = version
        self.cause = cause
        self.commitMono = commitMono
        self.commitWall = commitWall
        self.writer = writer
        self.lockWaitNs = lockWaitNs
        self.lockHoldNs = lockHoldNs
        self.expected = expected
        self.winningSeq = winningSeq
        self.winningTx = winningTx
        self.fields = fields
    }

    /// Starts with the seq so a sorted grep is the true order.
    public var traceLine: String {
        var line = "store seq=\(seq) tx=\(tx) \(txIndex)/\(txSize) \(key) \(kind.rawValue)"
        if let transition { line += " \(transition)" }
        if from != nil || to != nil { line += " \(from ?? "∅")→\(to ?? "∅")" }
        line += " v=\(prevVersion)→\(version) cause=\(cause)"
        if let by = cause.causedBySeq { line += " causedBySeq=\(by)" }
        if let epoch = cause.epoch { line += " epoch=\(epoch)" }
        if let expected { line += " expected=\(expected)" }
        if let winningSeq { line += " winner=seq:\(winningSeq)" + (winningTx.map { ",tx:\($0)" } ?? "") }
        line += " writer=\(writer) lock=\(lockWaitNs / 1000)/\(lockHoldNs / 1000)us"
        return line
    }
}

/// Nothing of a refused transaction is applied; the refusal is logged.
public enum StateRefusal: Error, Sendable, Equatable, CustomStringConvertible {
    case illegal(transition: String, key: StateKey, expected: [String], actual: String?)
    case missing(StateKey)
    case ownerNotAlive(StateKey)
    /// A watched key changed between `watch` and `exec`.
    case conflict(StateKey, watched: UInt64, now: UInt64)
    case unknownTransition(String)
    case wrongType(StateKey)
    case refused(String)

    public var description: String {
        switch self {
        case let .illegal(t, key, expected, actual):
            "illegal \(t) key=\(key) expected∈{\(expected.joined(separator: ","))} actual=\(actual ?? "∅")"
        case let .missing(key): "missing \(key)"
        case let .ownerNotAlive(key): "owner not alive \(key)"
        case let .conflict(key, watched, now): "conflict \(key) watched v\(watched) now v\(now)"
        case let .unknownTransition(name): "unknown transition \(name)"
        case let .wrongType(key): "wrong type \(key)"
        case let .refused(reason): "refused: \(reason)"
        }
    }
}

/// Taken under the lock.
public struct StateSnapshot: Sendable {
    public var scope: StateKey.Scope
    public var seq: UInt64
    public var takenAt: Date
    public var records: [StateKey: StateRecord]

    public init(scope: StateKey.Scope, seq: UInt64, takenAt: Date, records: [StateKey: StateRecord]) {
        self.scope = scope
        self.seq = seq
        self.takenAt = takenAt
        self.records = records
    }

    public func entity<E: StateEntity>(_ key: StateKey, as: E.Type = E.self) -> E? {
        if case let .entity(e)? = records[key]?.value { return e as? E }
        return nil
    }
}
