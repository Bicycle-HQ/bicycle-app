import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Hands the model's text, reply boundaries and tool calls to `SpokenReplyHistory` (which commits what played), reports `.answered`, and says "I didn't catch that." when a question got an empty transcript, unless `ConfirmationGate` holds a brief.
public actor AssistantContextAggregator: FrameProcessor {
    /// `SpeakerSink` must be handed the same one.
    private let replies: any SpokenReplies

    /// `nil` reads as nothing pending: a chain with no gate.
    private let confirmationPending: (@Sendable () async -> Bool)?

    /// Spoken once when a question got an empty answer.
    public static let unheardReply = "I didn't catch that."

    /// Required, no default: a default would let a split store configuration compile.
    public init(
        replies: any SpokenReplies,
        confirmationPending: (@Sendable () async -> Bool)? = nil
    ) {
        self.replies = replies
        self.confirmationPending = confirmationPending
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case is LLMTextFrame, is LLMResponseStartFrame, is TurnActedFrame:
            await replies.observe(frame)
            return .pass

        case let toolCall as ToolCallFrame:
            // `SpokenReplyHistory` notes the turn acted, and keeps the dispatch flag on the reply.
            await replies.observe(toolCall)
            return .pass

        case let end as LLMResponseEndFrame:
            guard let ended = await replies.endGeneration() else { return .pass }
            // A failed turn gets its `.failed` outcome from `LLMProcessor`; reporting `.answered` too would report it twice. A dispatch's outcome belongs to `ConfirmationGate`.
            if !ended.sawDispatchToolCall, end.stopReason != "error" {
                await push(OutcomeFrame(outcome: .answered(
                    VoiceReply(text: ended.text, dispatch: nil, refusalReason: nil)
                )))
            }
            return .pass

        case let outcome as OutcomeFrame:
            // An empty final is answered only when the last thing heard was a question; after a statement, silence is the person's choice. `.pass`: the outcome is not this rule's.
            if case .abandoned = outcome.outcome { await replies.observe(outcome) }
            guard case .idle = outcome.outcome else { return .pass }
            await promptIfAQuestionWentUnanswered(push: push)
            return .pass

        default:
            return .pass
        }
    }

    private func promptIfAQuestionWentUnanswered(push: Push) async {
        guard await replies.lastReplyIsAnUnpromptedQuestion else { return }
        // While the gate holds a brief it owns this silence.
        if let confirmationPending, await confirmationPending() { return }
        // Claimed before the push: the push suspends and a second empty final could slip past.
        guard await replies.claimUnheardPrompt() else { return }
        await push(TTSTextFrame(chunk: SpeechChunk(text: Self.unheardReply, isMidSentence: false)))
    }
}
