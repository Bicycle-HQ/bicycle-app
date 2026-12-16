import Foundation
import Base
import VoiceTurn

// After a question interrupts a walk, the reply ends on "Shall I continue with the walk?"; the walk
// never resumes by itself. Applied after every other rule; a question the plan itself ends on keeps
// its place.

extension Decide.TurnRules {

    /// Only when a walk is paused and the plan answers without taking the picture: on the paused frame, or voice only.
    func continueWalkOffer(_ made: Decide.TurnPlan) -> Decide.TurnPlan {
        guard let frame = board.pausedWalk, !frame.ended else { return made }
        let root = frame.root ?? Address(surface: frame.island, part: frame.statement)
        let step = frame.frame + 1
        func note(_ outcome: String) -> String {
            "[canvas island-plan] walk continue offer \(outcome) surface=\(root.surface) step=\(step)/\(frame.frameCount)"
        }
        func kept(_ reason: String) -> Decide.TurnPlan {
            var plan = made
            plan.planNotes.append(note("not planned reason=\(reason)"))
            return plan
        }
        // A turn answering a held offer is not a question over the walk.
        if made.answersOffer != nil { return kept("answers_an_offer") }
        if case .offerReply = made.intent { return kept("answers_an_offer") }
        // A turn that takes the picture or controls the walk decides the walk itself.
        guard made.answersOnFrame != nil || Self.isVoiceOnly(made) else { return kept("plan_takes_the_picture") }
        guard !made.stopsWalk else { return kept("plan_stops_the_walk") }
        guard made.voiceBudget != .none, made.pieces.contains(where: { $0.content == .voice }) else {
            return kept("no_reply")
        }
        if let own = made.offer { return kept("plan_offer kind=\(own.kind.traceName)") }
        var offered = made
        offered.offer = Decide.Offer(asked: Decide.Line.continueWalk, kind: .continueWalk(root: root, step: step))
        offered.planNotes.append(note("planned")
                                 + " replaces=\(board.pendingOffer.map { $0.kind.traceName } ?? "none")")
        return offered
    }
}
