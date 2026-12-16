import Foundation
import Base
import VoiceTurn

// Answer forms are options of the one `which_action` ranking; rules only propose from board facts.

extension Decide.TurnRules {

    // MARK: Eligibility: rules propose

    var answerBoardEligible: [String] {
        var eligible = [Decide.ActionCatalogue.handBack, Decide.ActionCatalogue.acknowledge]
        if channels.best(for: [.spatial]) != nil { eligible.append("draw") }
        if channels.best(for: [.exact]) != nil { eligible.append("island_answer") }
        if !board.reports.isEmpty { eligible.append("report_answer") }
        // Board facts only; whether the turn is about its subject is the builder's.
        if board.skillIsland != nil { eligible.append("answer_feedback") }
        return eligible
    }

    /// A recall never authorizes work by itself: unless the person asked explicitly, no work is proposed.
    var recallKeepsWorkOut: Bool {
        let explicit = answers?.explicitBackgroundAction
        guard source == .recall || explicit != nil else { return false }
        return (explicit ?? 0) < t.explicitBackgroundAction
    }

    // MARK: Building the chosen answer

    func buildAnswer(_ key: String) -> Decide.TurnPlan {
        var rules = self
        rules.answerForm = key
        var fallback = rules
        fallback.answerForm = Decide.ActionCatalogue.handBack
        switch key {
        case Decide.ActionCatalogue.acknowledge:
            return plan(.answer, pieces: [voice()], budget: .oneAcknowledgingLine)
        case "report_answer":
            return rules.reportAnswer() ?? fallback.answerNow()
        case "answer_feedback":
            return rules.explanationFeedbackPlan() ?? fallback.answerNow()
        // The chosen place is where the answer goes.
        case "draw":
            let made = rules.respond()
            if Self.drawsOnWhiteboard(made) { return made }
            if made.explanation != nil { return rules.explanationOnWhiteboard() }
            return rules.drawnAnswer()
        case "island_answer":
            let made = rules.respond()
            if Self.writesIsland(made), !Self.drawsOnWhiteboard(made) { return made }
            if let way = made.explanation { return rules.explanationOnIsland(way, from: made) }
            return rules.islandAnswer()
        default:
            return rules.answerNow()
        }
    }

    /// The fixed layers decide noise, controls, offer replies and task stop/cancel/confirm before the ranking.
    func answerNow() -> Decide.TurnPlan {
        respond()
    }

    /// A large diagram that `drawn` would put on an island is drawn on the whiteboard here.
    func drawnAnswer() -> Decide.TurnPlan {
        let large = answers?.answerSize.map(t.isLargeAnswer) ?? false
        var made = drawn(by: visualScore.strongest, large: large)
        if !Self.drawsOnWhiteboard(made) { made = whiteboard(target: nil) }
        made.combinedDecisions = [visualScore.traceLine]
        made.planNotes.append("[canvas answer] form=draw by=which_action")
        return made
    }

    func explanationOnWhiteboard() -> Decide.TurnPlan {
        var made = explained(explainSelection(namedWhiteboard: true))
        made.planNotes.append("[canvas answer] form=draw by=which_action way_moved=whiteboard")
        return made
    }

    func islandAnswer() -> Decide.TurnPlan {
        let onIsland = placeRanking.taken?.surface.map { Address(surface: $0) }
        var made = island(amend: onIsland)
        made.planNotes.append("[canvas answer] form=island_answer by=which_action")
        return made
    }

    func explanationOnIsland(_ way: Decide.Explanation, from walked: Decide.TurnPlan) -> Decide.TurnPlan {
        var way = way
        way.place = .island
        var made = explainedIsland(way)
        made.explanation = way
        made.explainDecision = walked.explainDecision
        made.planNotes.append("[canvas answer] form=island_answer by=which_action way_moved=island")
        return made
    }

    /// The island form below its floor is spoken; a report or reaction is answered.
    func answerBelowFloor(_ key: String) -> Decide.TurnPlan {
        guard key == "draw", channels.best(for: [.spatial]) != nil else {
            return buildAnswer(Decide.ActionCatalogue.handBack)
        }
        var made = drawAsk()
        made.planNotes.append("[canvas answer] form=draw_ask by=below_floor")
        return made
    }

    /// An explanation or diagram format alone does not: both can be on an island.
    static func drawsOnWhiteboard(_ plan: Decide.TurnPlan) -> Bool {
        plan.explanation?.place == .whiteboard || plan.packWalk != nil
            || plan.actions.contains { if case .draw = $0 { true } else { false } }
            || plan.pieces.contains { piece in
                if case .whiteboard = piece.content { return true }
                return piece.drawing != nil
            }
    }

    static func writesIsland(_ plan: Decide.TurnPlan) -> Bool {
        plan.pieces.contains { if case .island = $0.content { true } else { false } }
    }

    // MARK: The board line

    /// One line per turn, for exact replays.
    var skillIslandLine: String {
        let island = board.skillIsland.map { held in
            "skill_island=\(held.surface) pack=\(held.skill) subject=\(held.subject ?? "none")"
                + " example=\(board.islandExample?.island == held.surface ? "yes" : "no")"
        } ?? "skill_island=none"
        return "[canvas board] " + island + " source=\(board.source.map { "\($0.id)" } ?? "none")"
            + " paused_walk=\(board.pausedWalk == nil ? "no" : "yes")"
            + " pack_walk=\(board.packWalk == nil ? "no" : (board.packWalk?.record == nil ? "yes" : "record"))"
    }

    // MARK: The fixed layers' line

    func fixedLayerLine(_ layer: String, _ action: String, reads: String = "") -> String {
        let ranked = actionRanking.traceLine(group: "work_start")
        let named = "layer=\(layer) group=fixed" + (reads.isEmpty ? "" : " " + reads)
        return ranked.replacingOccurrences(of: "layer=action group=work_start", with: named)
            .replacingOccurrences(of: #" outcome=.*$"#, with: " outcome=take:\(action)", options: .regularExpression)
    }
}
