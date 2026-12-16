import Foundation

/// How a dispatch's line meets speech already playing. On the outcome: only the gate and `DispatchSink` know if a person was asked.
public enum DispatchAnnouncement: Sendable, Equatable {
    /// Cut what is playing: the dispatch answers a permission prompt, which is now stale.
    case replace
    /// Say it after what is playing: the model's own sentences are the answer and must not be cut.
    case append
}
