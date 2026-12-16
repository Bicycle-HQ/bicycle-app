import Base
import Foundation

// No reply waits for its island.

/// The first of `resolve` or `fail` wins. Equality is identity, so carriers stay Equatable.
public final class PendingVisual: @unchecked Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case pending
        case ready(Address)
        case failed(String)
    }

    private let lock = NSLock()
    private var current: State = .pending

    public init() {}

    public var state: State {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    public func resolve(_ address: Address) { settle(.ready(address)) }

    public func fail(_ reason: String) { settle(.failed(reason)) }

    private func settle(_ state: State) {
        lock.lock(); defer { lock.unlock() }
        guard current == .pending else { return }
        current = state
    }

    // MARK: withdrawn after its author started

    private var withdrawn = false
    private var hook: (@Sendable () -> Void)?

    /// The app's hook runs once, now or when it is installed.
    public func withdraw() {
        lock.lock()
        guard !withdrawn else { lock.unlock(); return }
        withdrawn = true
        if current == .pending { current = .failed("withdrawn") }
        let run = hook
        hook = nil
        lock.unlock()
        run?()
    }

    public var isWithdrawn: Bool {
        lock.lock(); defer { lock.unlock() }
        return withdrawn
    }

    /// Set after a withdraw, it runs at once.
    public var onWithdraw: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return hook }
        set {
            lock.lock()
            if withdrawn {
                lock.unlock()
                newValue?()
                return
            }
            hook = newValue
            lock.unlock()
        }
    }

    public static func == (lhs: PendingVisual, rhs: PendingVisual) -> Bool { lhs === rhs }
}
