import Foundation

/// Runs blocking work on a dispatch queue so it does not hold a thread of Swift's cooperative pool.
public enum OffPool {
    public static func run<T: Sendable>(qos: DispatchQoS.QoSClass = .utility,
                                        _ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            DispatchQueue.global(qos: qos).async { continuation.resume(returning: body()) }
        }
    }
}
