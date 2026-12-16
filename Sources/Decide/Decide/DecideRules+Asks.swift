import Foundation
import Base

extension Decide.TurnRules {

    /// A pressed ask button does what a sure yes, no or pick in words does, with no Jev. Decide holds the pressed
    /// ask as the board's offer; none means it was already answered.
    func pressedAsk() -> Decide.TurnPlan? {
        guard let press = turn.pressed else { return nil }
        let line = "[canvas island-plan] click button=ask action=\(press.actionID)"
        guard let offer = board.pendingOffer else {
            return noted(plan(.noise, pieces: [], budget: .none), line + " outcome=already-answered")
        }
        let reply: Decide.OfferReply = press.actionID == AskAction.noID ? .decline : .accept
        let made: Decide.TurnPlan? = switch press.actionID {
        case AskAction.yesID: pressedYes(offer)
        case AskAction.noID: pressedNo(offer)
        default: AskAction.choiceKey(press.actionID).flatMap { picked($0, offer) }
        }
        // The press is an answer even when its action has nothing left to act on.
        let answered = made ?? answering(reply, plan(.offerReply(reply), pieces: [voice()], budget: .short))
        return noted(answered, line + " kind=\(offer.kind.traceName) outcome=\(made == nil ? "voice" : "acted")")
    }

    private func pressedYes(_ offer: Decide.Offer) -> Decide.TurnPlan? {
        if case let .dropLoopForWork(pack, request) = offer.kind {
            return dropLoopReply(pack: pack, request: request, yes: true, line: "[canvas rank] layer=click group=loops")
        }
        return accept(offer)
    }

    private func pressedNo(_ offer: Decide.Offer) -> Decide.TurnPlan? {
        if case let .dropLoopForWork(pack, request) = offer.kind {
            return dropLoopReply(pack: pack, request: request, yes: false, line: "[canvas rank] layer=click group=loops")
        }
        return declinePlan(offer)
    }

    /// The option `key` of a choice ask.
    private func picked(_ key: String, _ offer: Decide.Offer) -> Decide.TurnPlan? {
        switch offer.kind {
        case let .choosePart(surface, options, words, mode):
            return options.first { $0.key == key }.map { option in
                answering(.accept, editPlan(Address(surface: surface, part: option.key), mode: mode, words: words,
                                            section: Self.section(option.label)))
            }
        case let .waysDeeper(_, options, pr):
            guard options.contains(where: { $0.key == key }) else { return nil }
            return wayDeeper(key, pr: pr).map { answering(.accept, $0) }
        case let .chooseAction(_, _, request):
            return answering(.accept, chosenAction(Decide.ActionCatalogue.normalised(key), request: request))
        case let .chooseIsland(first, second, request, forAnswer):
            guard key == first || key == second else { return nil }
            return chosenIsland(key, request: request, forAnswer: forAnswer)
        case let .brainstormOrOneShot(request):
            return brainstormOrOneShotChosen(key, request: request)
        case let .agentQuestion(question):
            return question.options.first { $0.key == key }.map { option in
                answering(.accept, plan(.offerReply(.accept), pieces: [voice()], budget: .short,
                                        actions: [.answerAgent(questionID: question.questionID, item: question.item,
                                                               answer: option.label)]))
            }
        default:
            return nil
        }
    }
}
