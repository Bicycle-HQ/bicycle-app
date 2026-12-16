import Foundation
import Base

public enum SpeechStreamEvent: Sendable, Equatable {
    /// Grows monotonically within one utterance.
    case partial(String)
    /// Carries the final transcript; no further call is needed.
    case endOfUtterance(String)
}

/// Events arrive via `onEvent` because `StreamingEouAsrManager.process` always returns "".
/// `eouDebounceMs` is actor-isolated, so it is taken at construction.
public protocol SpeechStreaming: Sendable {
    /// Events arrive on `onEvent` until `reset()`.
    func start(onEvent: @escaping @Sendable (SpeechStreamEvent) -> Void) async throws
    /// Never blocks on the model.
    func append(_ audio: CapturedAudio) async throws
    func reset() async
}

/// A captured `var` in a `@Sendable` closure does not compile under Swift 6.
public final class Collected<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    public init() {}

    public func append(_ element: Element) {
        lock.lock(); storage.append(element); lock.unlock()
    }
    public var values: [Element] {
        lock.lock(); defer { lock.unlock() }; return storage
    }
}
