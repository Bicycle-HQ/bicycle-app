import Base
import Foundation

public struct DrawOutcome: Equatable, Sendable {
    public let sentence: String
    public let wrote: Bool
    public init(sentence: String, wrote: Bool) { self.sentence = sentence; self.wrote = wrote }
}

/// Takes a `CancelToken` because `expand` shells out to the code graph and a barge-in must stop it.
public protocol CanvasDrawing: Sendable {
    func draw(_ operations: [DrawOperation], cancellation: CancelToken?) async -> DrawOutcome
    func draw(_ operations: [DrawOperation], allowingClear: Bool,
              cancellation: CancelToken?) async -> DrawOutcome
}

extension CanvasDrawing {
    /// A protocol requirement cannot carry a default argument.
    public func draw(_ operations: [DrawOperation]) async -> DrawOutcome {
        await draw(operations, cancellation: nil)
    }

    /// The real drawer overrides this to enforce the destructive-operation guard.
    public func draw(_ operations: [DrawOperation], allowingClear: Bool,
                     cancellation: CancelToken?) async -> DrawOutcome {
        await draw(operations, cancellation: cancellation)
    }
}
