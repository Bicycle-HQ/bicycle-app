import Base
import Foundation

// Not in Base: it carries `PendingVisual`, a class with behaviour.

/// Pushed ahead of the reply's text on a turn with a visual piece; `SpeakerSink` reads the turn for its floor and trace.
public struct HoldTargetFrame: Frame {
    public let turn: UUID
    public let visual: PendingVisual
    public init(turn: UUID, visual: PendingVisual) {
        self.turn = turn
        self.visual = visual
    }
}
