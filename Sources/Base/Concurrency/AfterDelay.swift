import Foundation
import Synchronization

/// Runs `work` once, `seconds` from now, off the caller's actor; Swift concurrency so it also runs on WASI (no Dispatch).
/// No ordering between two pending runs.
public func afterDelay(_ seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) {
    let delay = Duration.seconds(max(0, seconds))
    Task.detached(priority: .utility) {
        try? await sleepWithoutStalling(for: delay)
        work()
    }
}

/// Use for any long sleep in portable code: on wasmtime a short timer can queue behind a pending long one,
/// so long sleeps are cut into `WASITimers.slice` pieces.
public func sleepWithoutStalling(for duration: Duration) async throws {
    #if os(WASI)
    guard WASITimers.slicing else {
        try await Task.sleep(for: duration)
        return
    }
    let slice = WASITimers.slice
    let clock = ContinuousClock()
    let deadline = clock.now + duration
    while clock.now < deadline {
        try await Task.sleep(for: min(slice, deadline - clock.now))
    }
    #else
    try await Task.sleep(for: duration)
    #endif
}

/// A negative wait does not sleep.
public func sleepWithoutStalling(seconds: TimeInterval) async throws {
    try await sleepWithoutStalling(for: .seconds(max(0, seconds)))
}

public enum WASITimers {
    private static let state = Atomic<Bool>(true)

    /// The browser entry sets it `false` once, before any work starts.
    public static var slicing: Bool {
        get { state.load(ordering: .relaxed) }
        set { state.store(newValue, ordering: .relaxed) }
    }

    /// The longest single `Task.sleep` a sliced sleep makes.
    public static let slice = Duration.milliseconds(10)
}
