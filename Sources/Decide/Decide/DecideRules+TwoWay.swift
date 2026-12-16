import Foundation
import Base

// Answer now, go deeper: an agent goes deeper when the context falls short or the skill says
// `deeper: always`, and fills the same island.

extension Decide.TurnRules {

    static func hasIsland(_ plan: Decide.TurnPlan) -> Bool {
        plan.pieces.contains { if case .island = $0.content { true } else { false } }
    }

    static func sendsAgent(_ plan: Decide.TurnPlan) -> Bool {
        plan.actions.contains { if case let .dispatch(ref) = $0 { ref.task == nil } else { false } }
    }

    /// nil when the answer now is not on an island.
    func answerNowGoDeeper() -> Decide.TurnPlan? {
        guard turn.source != .click else { return nil }
        let now = respondPlan(coverageGate, source: answerSourceRead)
        guard let piece = now.pieces.first(where: { if case .island = $0.content { true } else { false } }),
              let subject = piece.reserved?.surface ?? piece.target?.surface else { return nil }
        var made = now
        // An amend's writer is its one answerer; the voice answers and checks only on a new island.
        if !now.writerAnswers { made.voiceBudget = .answerAndCheck }
        if !Self.sendsAgent(made) {
            // A pack's island is filled by its deep run, briefed with its `deep_brief`, once per subject.
            let pack = skillPick.flatMap { PresentationSkillRegistry.shared.skill($0) }
            let check = pack.map(deeperCheck) ?? .noBrief
            if case .alreadyRun = check {
                // The subject already has its deep run: no second one.
                if let pack, let note = deepRunRefusedNote(pack, check) { Trace.line(note) }
                return nil
            } else if case let .send(ref) = check {
                made.actions.append(.dispatch(ref))
                made.planNotes.append("[canvas island-plan] two-way deep run skill=\(pack?.tag ?? "none") brief=deep_brief")
            } else {
                made.actions.append(.dispatch(Decide.TaskRef(task: nil, action: .new)))
            }
        }
        made.twoWaySubject = subject
        made.planNotes.append("[canvas island-plan] two-way quick island subject=\(subject)"
                              + " placement=\(made.placement.traceName)")
        return made
    }

    /// A `deeper: always` pack sends its deep run on the first plan that writes its island. Every
    /// deep run goes through the board's agent harness.
    func withPackDeepWork(_ plan: Decide.TurnPlan) -> Decide.TurnPlan {
        guard Self.hasIsland(plan), !Self.sendsAgent(plan),
              let id = plan.authorSkill ?? skillPick, id != PresentationSkill.generalID,
              let skill = PresentationSkillRegistry.shared.skill(id), skill.deeper == "always" else { return plan }
        var made = plan
        let check = deeperCheck(skill)
        let runner = skill.presentation.deepRunner == "agent" ? "agent"
            : "agent (pack says \(skill.presentation.deepRunner); every deep run uses the agent harness)"
        switch check {
        case let .alreadyRun(why):
            made.planNotes.append("[canvas island-plan] pack deep work skill=\(skill.tag) site=finalize"
                                  + " sent=\(Self.deepCheckNote(check))")
            if let note = deepRunRefusedNote(skill, check) { made.planNotes.append(note) }
            // The deep run is still working: the voice says the fuller map is still coming.
            if why == "working" {
                let goal = "- A background agent is still mapping this subject in full. Answer from what you have "
                    + "now, and say in your own words that its fuller map is still coming."
                made.voiceTask = [made.voiceTask, goal].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            }
            return made
        case var .send(ref):
            // The deep run starts with the turn: no brief review stops it.
            ref.reviewAsked = false
            made.actions.append(.dispatch(ref))
        case .noBrief:
            var ref = Decide.TaskRef(task: nil, action: .new)
            ref.reviewAsked = false
            made.actions.append(.dispatch(ref))
        }
        if made.authorSkill == nil { made.authorSkill = PresentationSkill.normalisedID(skill.id) }
        // The same island the plan writes, when the pack's deep run fills it.
        if skill.fillsSameIsland, made.twoWaySubject == nil,
           let piece = made.pieces.first(where: { if case .island = $0.content { true } else { false } }),
           let subject = piece.reserved?.surface ?? piece.target?.surface {
            made.twoWaySubject = subject
            made.planNotes.append("[canvas island-plan] same-island quick island subject=\(subject)")
        }
        made.planNotes.append("[canvas island-plan] pack deep work skill=\(skill.tag) site=finalize deeper=always"
                              + " runner=\(runner) brief=\(check == .noBrief ? "turn" : "deep_brief")"
                              + " subject=\(subjectInPlay(for: skill).map { $0.revisionKey ?? $0.key } ?? "none")"
                              + " island=\(made.twoWaySubject ?? "none")")
        // A pack answer that sends the deep run gets the answer-and-check budget: with gist-and-nudge the voice stated a guess as the answer.
        if made.intent == .answer, made.voiceBudget == .gistAndNudge, made.offer == nil,
           made.skillSection == nil, made.packWalk == nil, made.walk == nil, made.sourceAnswer == nil,
           made.answersOnFrame == nil, !board.hasSpokenGist {
            made.voiceBudget = .answerAndCheck
            made.planNotes.append("[canvas island-plan] pack deep work budget=answer_and_check was=gist_and_nudge")
        }
        if made.twoWayDecision != nil {
            made.twoWayDecision = twoWayLine(made, gate: coverageGate, source: answerSourceRead)
        }
        return made
    }

    /// The two decisions of a respond turn, logged as `two-way decided op=…`.
    func twoWayLine(_ plan: Decide.TurnPlan, gate: CoverageGate?, source: AnswerSourceRead?) -> String {
        let answersNow = plan.pieces.contains { piece in
            switch piece.content {
            case .voice, .island, .whiteboard, .steps: true
            default: false
            }
        }
        let deeper = Self.sendsAgent(plan)
        let island = Self.hasIsland(plan)
        let reason: String
        if deeper {
            if let subject = plan.twoWaySubject {
                reason = "context-short subject=\(subject)"
            } else if let skill = plan.authorSkill, plan.planNotes.contains(where: { $0.contains("deeper_check=dispatch") }) {
                reason = "skill=\(skill)"
            } else if plan.planNotes.contains(where: { $0.contains("deeper=always") }) {
                reason = "skill=\(skillPick ?? "none") deeper=always"
            } else if !answersNow {
                reason = "answer-outside-context"
            } else {
                reason = "context-short voice-only"
            }
        } else if let source {
            reason = source.blocked.map { "blocked=\($0)" } ?? (source.needsLookup == true ? "not-sent" : "covered")
        } else if let gate {
            reason = gate.fallsShort ? (gate.blocked.map { "blocked=\($0.split(separator: " ").first ?? "") " } ?? "")
                + "not-sent" : "covered"
        } else {
            reason = "coverage-not-read"
        }
        return "answer_now=\(answersNow ? "yes" : "no") deeper=\(deeper ? "yes" : "no") reason=\(reason)"
            + " island=\(island ? "yes" : "no")"
    }
}
