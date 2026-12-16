import Base
import Foundation

/// Runs the turn-start step (flush the board's narration, record the conversation, topic and
/// running work) before the voice model reads the turn's context. The request passes on unchanged.
public actor TurnStartProcessor: FrameProcessor {
    private let onTurnStart: @Sendable (LLMRequestFrame) async -> Void

    public init(onTurnStart: @escaping @Sendable (LLMRequestFrame) async -> Void) {
        self.onTurnStart = onTurnStart
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard let request = frame as? LLMRequestFrame else { return .pass }
        // One line before and one after the step, so a turn that stops here names where.
        let op = request.operationID.uuidString.prefix(8)
        let begun = ContinuousClock.now
        Trace.line("turn start step=begin op=\(op) ms=0")
        await onTurnStart(request)
        let ms = Int((ContinuousClock.now - begun) / .milliseconds(1))
        Trace.line("turn start step=handed_to_voice op=\(op) ms=\(ms)")
        TurnStages.stamp("request→turn_start", request.operationID)
        return .pass
    }
}
