import Foundation
import Base

// Sits directly after the voice model, so no later node (transcript, TTS, heard text) ever sees a cue marker.

/// State updates before each `await push`; `interrupted(push:)` replaces the stream rather than emptying it.
public actor CueProcessor: FrameProcessor {
    private var stream = CueStream()
    private let trace: @Sendable (String) -> Void
    private let resetCues: @Sendable (CueReset) -> Void
    private var replyOpen = false
    /// A late act opens a second reply inside one user turn; that is not a new reply for the cues.
    private var lastTurnID: UUID?
    /// Whiteboard and report rows point at parts, not islands, and are not reported.
    private let onIslandMention: @Sendable (String) async -> Void
    /// Kept past the reply's end: the table is cleared before the last cues are emitted.
    private var surface: CueTable.Surface?
    private var walkSurface: SurfaceID?

    public init(resetCues: @escaping @Sendable (CueReset) -> Void = { _ in },
                onIslandMention: @escaping @Sendable (String) async -> Void = { _ in },
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.resetCues = resetCues
        self.onIslandMention = onIslandMention
        self.trace = trace
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case let table as CueTableFrame:
            stream.table = table.table
            surface = table.table?.surface
            walkSurface = table.table?.walkSurface
            trace("cue table rows=\(table.table?.rows.count ?? 0)" + (walkSurface != nil ? " walk=yes" : ""))
            return .consumed

        case let start as LLMResponseStartFrame:
            // Cues accumulate within one user turn; the next turn clears them.
            let opensTurn: Bool
            if let turnID = start.turnID {
                opensTurn = turnID != lastTurnID
                lastTurnID = turnID
            } else {
                opensTurn = !replyOpen
            }
            replyOpen = true
            if opensTurn { resetCues(.replyOpened) }
            // A second start inside one reply resolves what the parser holds, ahead of the start frame.
            await emit(stream.replyStarted(), push: push)
            return .pass

        case let text as LLMTextFrame:
            await emit(stream.feed(text.delta), push: push)
            return .consumed

        case is LLMTextBlockEndFrame, is ConfirmationRequestFrame:
            await emit(stream.blockEnded(), push: push)
            return .pass

        case is LLMResponseEndFrame:
            replyOpen = false
            let outputs = stream.replyEnded()
            stream.table = nil
            await emit(outputs, push: push)
            return .pass

        default:
            return .pass
        }
    }

    public func interrupted(push: Push) async {
        await interrupted(reason: .bargeIn, push: push)
    }

    /// Ending the conversation clears kept glows; a barge-in or cut drops only parked cues.
    public func interrupted(reason: InterruptionReason, push: Push) async {
        stream = CueStream()
        replyOpen = false
        lastTurnID = nil
        resetCues(reason == .stopped ? .conversationEnded : .bargeIn)
    }

    private func emit(_ outputs: [CueStream.Output], push: Push) async {
        for line in stream.takeDrops() { trace(line) }
        for output in outputs {
            switch output {
            case let .text(value):
                await push(LLMTextFrame(delta: value))
            case let .cue(kind, offset):
                if surface == .island, case let .show(address) = kind, !ControlPointer.isPointer(address) {
                    await onIslandMention(address.surface)
                }
                // Only a cue on the walk's own surface is a walk step.
                let onWalk: Bool
                if let walkSurface, case let .show(address) = kind { onWalk = address.surface == walkSurface } else { onWalk = false }
                await push(CueFrame(kind: kind, offset: offset, walk: onWalk))
            }
        }
    }
}
