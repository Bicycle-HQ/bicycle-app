import Foundation
import Base

extension Decide {
    /// An agent asks before an outside action: the voice asks once and an island holds the same question. With a task, a yes confirms to it.
    static func consentPlan(task: UUID?, _ effect: Effect, question: String, _ urgency: Urgency,
                            channels: ChannelRegistry) -> TurnPlan {
        var pieces = [Piece(id: "consent-question", channel: eventVoiceChannel(channels),
                            content: .line(question), urgency: urgency)]
        if let island = channels.best(for: [.interactive]) {
            pieces.append(Piece(id: "consent-decision", channel: island.id,
                                content: .decision(question: question)))
        }
        return TurnPlan(intent: .answer, pieces: pieces, placement: .none, voiceBudget: .none,
                        offer: task.map { Offer(asked: question, kind: .consent(task: $0)) },
                        grounding: .covered, source: .event, version: 1, actor: .localPerson)
    }
}
