import Foundation

/// Ordered background writes: a serial queue where Dispatch exists, inline on WASI, which has no threads.
public final class SerialWriter: Sendable {
    #if os(WASI)
    public init(label: String) {}
    public func async(_ work: @escaping @Sendable () -> Void) { work() }
    public func async(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) { afterDelay(seconds, work) }
    public func sync<T>(_ work: () throws -> T) rethrows -> T { try work() }
    #else
    private let queue: DispatchQueue
    public init(label: String) { queue = DispatchQueue(label: label, qos: .utility) }
    public func async(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }
    public func async(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }
    public func sync<T>(_ work: () throws -> T) rethrows -> T { try queue.sync(execute: work) }
    #endif
}
