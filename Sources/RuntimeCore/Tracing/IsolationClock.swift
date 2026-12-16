import Foundation

/// Process-wide: the microphone and the pipeline's `TraceProcessor` share no object.
public enum IsolationClock {
    public struct Span: Sendable, Equatable {
        public var chunks = 0
        public var isolationMs = 0.0
        public var maxIsolationMs = 0.0
        public var addedDelayMs = 0.0

        public init() {}

        public var meanIsolationMs: Double { chunks == 0 ? 0 : isolationMs / Double(chunks) }
        public var meanAddedDelayMs: Double { chunks == 0 ? 0 : addedDelayMs / Double(chunks) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var span = Span()

    /// `addedDelayMs` is from the tap callback to delivery.
    public static func record(isolationMs: Double, addedDelayMs: Double) {
        lock.lock()
        span.chunks += 1
        span.isolationMs += isolationMs
        span.maxIsolationMs = max(span.maxIsolationMs, isolationMs)
        span.addedDelayMs += addedDelayMs
        lock.unlock()
    }

    nonisolated(unsafe) private static var latestDelayMs = 0.0

    /// Lets `RecentSpeech` place its window on the audio clock; 0 when capture stops.
    public static func noteCaptureDelay(ms: Double) {
        lock.lock()
        latestDelayMs = ms
        lock.unlock()
    }

    public static var captureDelaySeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return latestDelayMs / 1000
    }

    public static func take() -> Span? {
        lock.lock(); defer { lock.unlock() }
        let taken = span
        span = Span()
        return taken.chunks == 0 ? nil : taken
    }
}
