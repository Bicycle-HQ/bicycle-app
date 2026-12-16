import Foundation
import Base
import VoiceTurn

// The ask to draw: a follow-up whose answer would be voice only is drawn, asked about, or left as voice, in three bands (J3) on the picture chooser's U for its chosen way.

extension Decide.TurnRules {

    /// One owner: upgrades only a voice-only plan, after the rules that draw. Below `askDrawLow`
    /// voice; from it, ask. The bands are provisional (see `Thresholds.askDrawHigh`).
    func askToDraw(_ made: Decide.TurnPlan) -> Decide.TurnPlan {
        let selection = explainSelection()
        let chosenWay = selection.explanation
        let structure: Double? = Self.answersAnyExplainWay(answers) ? selection.mainU : nil
        let wantsWalk = answers?.wantsWalk
        let purposeTop = answers?.purpose.map { ($0.value.rawValue, $0.confidence) }
        let understand = probability(.purpose, JevAnswers.Purpose.understandConcept.rawValue, top: purposeTop)
        func note(_ outcome: String) -> String {
            "[canvas island-plan] route=ask_draw"
                + " way=" + (chosenWay?.main.rawValue ?? "none")
                + " way_u=" + (structure.map { String(format: "%.2f", $0) } ?? "unanswered")
                + " way_place=" + (chosenWay.map { Decide.wayPlace($0).rawValue } ?? "none")
                + " runner_up=" + (selection.runnerUp.map { "\($0.way.rawValue):\(String(format: "%.2f", $0.u))" } ?? "none")
                + " on_data_structure=" + (answers?.onDataStructure.map { String(format: "%.2f", $0) } ?? "unanswered")
                + String(format: " high=%.2f low=%.2f", t.askDrawHigh, t.askDrawLow)
                + " wants_walk=" + (wantsWalk.map { String(format: "%.2f", $0) } ?? "unanswered")
                + String(format: " wants_walk_cut=%.2f", t.wantsWalkCut)
                + " purpose_understand_concept=" + (understand.map { String(format: "%.2f", $0) } ?? "unanswered")
                + " held_pack=" + (Self.heldPack(board).map { $0.skill.tag } ?? "none")
                + " source=\(source.rawValue) outcome=" + outcome
        }
        func skipped(_ reason: String) -> Decide.TurnPlan {
            var kept = made
            kept.planNotes.append(note("skipped reason=" + reason))
            return kept
        }
        guard answers != nil else { return skipped("no_answers") }
        guard turn.source != .click, turn.anchors.isEmpty, !onlyAcknowledges else {
            return skipped("not_a_spoken_question")
        }
        guard Self.isVoiceOnly(made) else { return skipped("plan_not_voice_only") }
        // A follow-up: a pack is held, or none is picked. A picked pack with none held is its opening, which owns its own gate.
        if Self.heldPack(board) == nil, let pick = skillPick, pick != PresentationSkill.generalID {
            return skipped("pack_opening pick=\(pick)")
        }
        guard let understand, understand >= t.choiceConfidenceFloor else { return skipped("purpose") }
        guard (wantsWalk ?? 0) < t.wantsWalkCut else { return skipped("wants_walk_at_cut") }
        let place = probability(.namedPlace, JevAnswers.NamedPlace.none.rawValue, top: namedPlaceTop)
        if let place, place < t.choiceConfidenceFloor { return skipped("named_place") }
        let formatTop = answers?.namedFormat.map { ($0.value.rawValue, $0.confidence) }
        let format = probability(.namedFormat, JevAnswers.NamedFormat.none.rawValue, top: formatTop)
        if let format, format < t.choiceConfidenceFloor { return skipped("named_format") }
        // A question during a walk is answered on its frame.
        if board.pausedWalk != nil { return skipped("paused_walk") }
        guard let structure else { return skipped("explain_way_unanswered") }
        // The ranking chose the answer's form; at or above `askDrawHigh` this rule still only asks.
        guard structure >= t.askDrawLow, let chosen = chosenWay else {
            var kept = made
            kept.planNotes.append(note("voice"))
            return kept
        }
        // The line asks about the whiteboard, so an island way is not asked.
        if Decide.wayPlace(chosen) == .island { return skipped("way_on_island way=\(chosen.main.rawValue)") }
        // One question at a time: a held offer stays held.
        if let held = board.pendingOffer { return skipped("offer_pending kind=\(held.kind.traceName)") }
        if let planned = made.offer { return skipped("plan_offer kind=\(planned.kind.traceName)") }
        if let declined = board.drawDeclinedSubject, !subjectChanged {
            return skipped("declined subject=\"\(declined.prefix(60))\"")
        }
        var asked = made
        asked.voiceBudget = .gistAndNudge
        asked.offer = Decide.Offer(asked: Decide.Line.drawOnBoard, kind: .drawOnBoard(subject: turn.text))
        asked.sourceAnswer?.endsOnQuestion = Decide.Line.drawOnBoard
        asked.voiceTask = (asked.voiceTask.map { $0 + " " } ?? "")
            + "In this reply, answer in one or two sentences, in your own words. Then end on Bicycle's question."
        asked.planNotes.append(note(structure >= t.askDrawHigh ? "ask reason=ranked_answer" : "ask"))
        return asked
    }

    /// The chooser's picture: an island way's explained island, else the held pack's walk, else the chosen whiteboard way. `nil` when the held pack does not walk on the whiteboard.
    func askDrawWalk() -> Decide.TurnPlan? {
        let chosen = explainSelection().explanation
        if let chosen, Decide.wayPlace(chosen) == .island {
            var island = chosen
            island.place = .island
            island.forced = true
            return explained(Decide.ExplainWaySelection(scores: explainSelection().scores, explanation: island),
                             budget: .gistAndNudge)
        }
        if let held = Self.heldPack(board) {
            guard packWalksOnWhiteboard(held.skill) else { return nil }
            return packWhiteboardWalk(held.skill)
        }
        let selection = explainSelection(namedWhiteboard: true)
        var explanation = selection.explanation
            ?? Decide.Explanation(main: .stateWalk, place: .whiteboard, newcomer: answers?.newcomer ?? 0)
        if !Decide.whiteboardWays.contains(explanation.main) { explanation.main = .stateWalk }
        explanation.place = .whiteboard
        // The ask to draw chose the walk: the example writer may not decline it.
        explanation.forced = true
        return explained(Decide.ExplainWaySelection(scores: selection.scores, explanation: explanation,
                                                    forcedBy: selection.forcedBy),
                         budget: .gistAndNudge)
    }

    static func answersAnyExplainWay(_ answers: JevAnswers?) -> Bool {
        guard let answers else { return false }
        return [answers.actsOnThings, answers.stateChanges, answers.branches, answers.actorsExchange,
                answers.timeOrder, answers.causalChain, answers.onDataStructure, answers.structureOnly,
                answers.handsOff, answers.namedStates, answers.tablesAndRelations, answers.dataPath,
                answers.fixedStages, answers.planVersusBuilt, answers.measuredNumbers].contains { $0 != nil }
    }

    /// `continues_subject` new at its cut. Unanswered is not a change.
    var subjectChanged: Bool {
        let new = answers?.probabilities[JevAnswers.Key.continuesSubject.rawValue]?["new"]
            ?? answers?.continuesSubject.map { $0.value == "new" ? $0.confidence : 0 }
        return (new ?? 0) >= t.continuesSubjectCut
    }

    /// Voice pieces only: no action, walk, placement, frame or section. An offer is read by `askToDraw` itself.
    static func isVoiceOnly(_ plan: Decide.TurnPlan) -> Bool {
        plan.intent == .answer && plan.placement == .none && plan.actions.isEmpty && plan.walk == nil
            && !plan.pieces.isEmpty && plan.pieces.allSatisfy { $0.content == .voice }
            && plan.answersOnFrame == nil && !plan.answersFeedback && plan.skillSection == nil
    }
}
