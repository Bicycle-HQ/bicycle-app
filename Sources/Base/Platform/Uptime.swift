import Foundation
#if canImport(Dispatch) && !os(WASI)
import Dispatch
#endif

/// Monotonic nanoseconds, for differences only (zero is arbitrary). On WASI, from `SuspendingClock`, which also stops in sleep.
public func uptimeNanoseconds() -> UInt64 {
    #if canImport(Dispatch) && !os(WASI)
    return DispatchTime.now().uptimeNanoseconds
    #else
    let elapsed = SuspendingClock.now - uptimeZero
    let (seconds, attoseconds) = elapsed.components
    return UInt64(max(0, seconds)) &* 1_000_000_000 &+ UInt64(max(0, attoseconds) / 1_000_000_000) &+ 1
    #endif
}

#if !(canImport(Dispatch) && !os(WASI))
private let uptimeZero = SuspendingClock.now
#endif
