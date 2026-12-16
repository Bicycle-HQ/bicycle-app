import Foundation
import Base

/// Enforces I3: at most one terminal `OutcomeFrame` per started turn. Under-firing must be fixed at the source.
public actor OutcomeGate: FrameProcessor {
    /// Opened by `UserStoppedSpeakingFrame`, the same frame `TraceProcessor` opens a trace on.
    private var turnIsOpen = false

    public private(set) var admitted = 0
    public private(set) var suppressed = 0

    public init() {}

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case is UserStoppedSpeakingFrame:
            turnIsOpen = true
            return .pass

        case is OutcomeFrame:
            guard turnIsOpen else {
                // No turn started: an outcome outside one is noise.
                suppressed += 1
                return .consumed
            }
            turnIsOpen = false
            admitted += 1
            return .pass

        default:
            return .pass
        }
    }

    /// No `interrupted` reset on purpose: this node resets before `TraceProcessor` pushes `.abandoned`, which a reset would swallow.
}
