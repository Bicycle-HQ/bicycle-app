import Synchronization

/// A fact one actor owns and others read on a hot path without hopping into that actor.
public final class LiveFlag: Sendable {
    private let state: Mutex<Bool>

    public init(_ value: Bool = false) {
        state = Mutex(value)
    }

    public var value: Bool { state.withLock { $0 } }

    public func set(_ value: Bool) {
        state.withLock { $0 = value }
    }
}

/// `LiveFlag` for any value.
public final class LiveValue<Value: Sendable>: Sendable {
    private let state: Mutex<Value>

    public init(_ value: Value) {
        state = Mutex(value)
    }

    public var value: Value { state.withLock { $0 } }

    public func set(_ value: Value) {
        state.withLock { $0 = value }
    }
}
