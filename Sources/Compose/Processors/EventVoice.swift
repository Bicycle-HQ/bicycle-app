import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

extension ReplyProcessor {
    /// Nobody spoke, so it is a note, not the person's words.
    static func eventMessage(_ plan: Decide.TurnPlan) -> ConversationMessage {
        ConversationMessage(role: .user, text: "[Canvas noticed] " + (plan.eventContext ?? ""))
    }

    static func eventMessages(_ frame: EventVoiceFrame) -> [ConversationMessage] {
        frame.history + [eventMessage(frame.plan)]
    }

    /// Written by the same template as a turn's brief.
    static func eventVoicePrompt(_ plan: Decide.TurnPlan, ran: [Decide.Action],
                                 board: Decide.BoardState) -> String {
        eventBrief(plan, ran: ran, board: board).rendered
    }

    static func isEventVoice(_ plan: Decide.TurnPlan) -> Bool {
        plan.source == .event && plan.eventContext != nil && plan.voiceBudget != .none
            && plan.pieces.contains { $0.content == .voice }
    }
}
