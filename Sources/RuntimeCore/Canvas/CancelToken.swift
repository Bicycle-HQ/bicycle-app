import Base
import Foundation

/// Stops a running child on demand. `cancel()` is thread-safe and idempotent; before launch it blocks `run()`.
public final class CancelToken: @unchecked Sendable {
    private let lock = Lock()
    private var cancelled = false
    private var onCancel: (() -> Void)?

    public init() {}

    public var isCancelled: Bool { lock.withLock { cancelled } }

    public func cancel() {
        let handler: (() -> Void)? = lock.withLock {
            cancelled = true
            defer { onCancel = nil }
            return onCancel
        }
        handler?()
    }

    /// If the token already fired before arming, the handler runs immediately.
    public func arm(_ handler: @escaping () -> Void) {
        let fired: Bool = lock.withLock {
            if cancelled { return true }
            onCancel = handler
            return false
        }
        if fired { handler() }
    }

    public func disarm() { lock.withLock { onCancel = nil } }
}
