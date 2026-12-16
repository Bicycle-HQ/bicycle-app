import Synchronization

/// A lock on `Mutex` (available on WASI) that keeps `lock.withLock { … }` call sites unchanged.
public final class Lock: Sendable {
    private let mutex = Mutex(())

    public init() {}

    public func withLock<Result>(_ body: () -> Result) -> Result {
        var result: Result?
        mutex.withLock { _ in result = body() }
        return result!
    }
}
