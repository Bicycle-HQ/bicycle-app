#if DEBUG
import Foundation
@testable import Base
@testable import Compose
@testable import Stage

/// Stands in for `SpeakerSink`'s history role in a chain with no speaker; passes every frame on.
actor PlaybackReports: FrameProcessor {
    let replies: SpokenReplyHistory

    init(_ replies: SpokenReplyHistory) { self.replies = replies }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case is SpokenTextFrame, is UtterancePlayedFrame, is TTSStoppedFrame,
             is ReplyReplacedFrame:
            await replies.observe(frame)
        default:
            break
        }
        return .pass
    }

    func interrupted(reason: InterruptionReason, push: Push) async {
        await replies.interrupted(reason: reason)
    }
}

extension ScriptedPipeline {
    /// The aggregator and the speaker-history stand-in, sharing one `SpokenReplyHistory` over `store`.
    static func replyHistory(_ store: ConversationHistoryStore,
                             before: [any FrameProcessor] = []) async -> ScriptedPipeline {
        let replies = SpokenReplyHistory(store: store)
        return await make(before + [AssistantContextAggregator(replies: replies), PlaybackReports(replies)])
    }
}
#endif
