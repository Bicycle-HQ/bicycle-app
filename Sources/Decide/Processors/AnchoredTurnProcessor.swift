import Foundation
import Base

/// Puts the highlighted island block on a spoken turn, between ASR and `UserContextAggregator`. The
/// selection closure is read per turn, never cached.
public actor AnchoredTurnProcessor: FrameProcessor {

    public struct Selection: Sendable, Equatable {
        public let islandID: String
        public let blockID: String?
        public let text: String?

        public init(islandID: String, blockID: String?, text: String?) {
            self.islandID = islandID
            self.blockID = blockID
            self.text = text
        }
    }

    private let selection: @Sendable () -> Selection?

    public init(selection: @escaping @Sendable () -> Selection?) {
        self.selection = selection
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard let transcription = frame as? TranscriptionFrame else { return .pass }
        // An empty transcript means "nothing decoded" to `ConfirmationGate`; never wrap it.
        guard !transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .pass
        }
        // Every way of not anchoring traces, so a missed anchor is greppable.
        guard let anchor = selection() else {
            Trace.line("anchor: nothing selected — the turn travels as a plain transcript")
            return .pass
        }
        // A selection outside a named block anchors nothing; `UserContextAggregator` would read a block-less context as a click.
        guard let blockID = anchor.blockID else {
            Trace.line(
                "anchor: selection in island=\(anchor.islandID) names no block — not anchored")
            return .pass
        }

        Trace.line("anchor: turn anchored to island=\(anchor.islandID) block=\(blockID)"
                             + " context=\(anchor.text?.count ?? 0) chars")
        // Consumed, not forwarded: one utterance is one turn.
        await push(UserTurnFrame(text: transcription.text, context: anchor.text,
                                 originIslandID: anchor.islandID, originBlockID: blockID,
                                 source: .speech, operationID: transcription.operationID))
        return .consumed
    }

    // No `interrupted(push:)` override: this node holds no per-turn state.
}
