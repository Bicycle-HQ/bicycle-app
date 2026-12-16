import Foundation

/// Nothing is wired to it yet.
public protocol EventSink: Sendable {
    func receive(_ event: Decide.Event)
}

public struct NoEventSink: EventSink {
    public init() {}
    public func receive(_ event: Decide.Event) {}
}
