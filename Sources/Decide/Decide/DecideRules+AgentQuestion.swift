import Foundation
import Base

extension Decide.TurnRules {

    /// A reply to a background agent's question goes back to that agent: a named option as its
    /// label, any other answer in the person's words. Anything else is an ordinary turn.
    func agentQuestionReply() -> Decide.TurnPlan? {
        guard turn.source != .click, case let .agentQuestion(offer)? = board.pendingOffer?.kind,
              answers != nil else { return nil }
        let reply = turnKindShare([.answerToOffer])
        let picked = choice(answers?.offerChoice).flatMap { key in offer.options.first { $0.key == key } }
        Trace.line("[canvas rank] layer=L2 group=fixed offer=agent_question:\(offer.questionID)"
                   + " turn_kind_answer_to_offer=\(Self.p(reply)) cut=\(t.choiceConfidenceFloor)"
                   + " option=\(picked?.key ?? "none")")
        guard reply >= t.choiceConfidenceFloor else { return nil }
        // The voice says the acknowledgement in its own words; the action tells it the answer went back.
        return plan(.offerReply(.accept), pieces: [voice()], budget: .short,
                    actions: [.answerAgent(questionID: offer.questionID, item: offer.item,
                                           answer: picked?.label ?? turn.text)])
    }
}
