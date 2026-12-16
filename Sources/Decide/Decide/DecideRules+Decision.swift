import Foundation
import Base
import VoiceTurn

// Decide skill pack: opens on Jev's skill pick or a yes to a brainstorm fork. While live, Jev reads
// each reply with `decide_move` and `decide_pick`; island clicks need no Jev.

extension Decide.TurnRules {

    var decisionPack: PresentationSkill? {
        PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.decisionSubject)
    }

    var decisionLive: Bool { board.decision?.isLive == true }

    // MARK: Opening

    /// `request` is the heard words when `nil`.
    func decisionOpenPlan(request: String? = nil, by: DecisionSession.OpenedBy) -> Decide.TurnPlan? {
        guard let pack = decisionPack else { return nil }
        let words = (request ?? heardWords).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        var made = plan(.answer, pieces: [voice()], budget: .short)
        made.decision = .open(request: words, by: by)
        made.voiceTask = Self.decisionGoals(pack)
            + "\nThis turn opens the decision" + (by == .fork ? " on a fork of the brainstorm: \"\(words)\"" : "")
            + ". Say back the choice in one sentence, in the person's terms. Say that you will start with one small"
            + " case and walk each option through it. Give no recommendation yet, and never say that work started."
        return made
    }

    static func decisionGoals(_ pack: PresentationSkill) -> String {
        "Presentation skill \(pack.tag). Goals for you, not lines to read out:\n"
            + pack.voiceGoals.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: The loop

    func decisionVoiced(_ session: DecisionSession, move: String, _ step: Decide.DecisionStep?, _ task: String,
                        source: String = "jev", budget: Decide.VoiceBudget = .short) -> Decide.TurnPlan {
        var made = plan(.answer, pieces: [voice()], budget: budget)
        made.decision = step
        made.voiceTask = task
        if source == "jev" { made.planNotes.append(decisionEvidence(outcome: step?.traceName ?? "none")) }
        made.planNotes.append("[canvas island-plan] decision move=\(move) step=\(step?.traceName ?? "none")"
                              + " phase=\(session.phase.rawValue) source=\(source)")
        return made
    }

    /// J6: every option probability, the cut and the outcome.
    func decisionEvidence(outcome: String) -> String {
        func spread(_ key: JevAnswers.Key) -> String {
            guard let probabilities = answers?.probabilities[key.rawValue], !probabilities.isEmpty else { return "unanswered" }
            return probabilities.sorted { $0.value > $1.value }.prefix(4)
                .map { "\($0.key):\(String(format: "%.3f", $0.value))" }.joined(separator: ",")
        }
        return "[canvas island-plan] decision judgment move=\(answers?.decideMove?.value.rawValue ?? "unanswered")"
            + " move_probabilities=\(spread(.decideMove))"
            + " pick=\(answers?.decidePick?.value ?? "unanswered") pick_probabilities=\(spread(.decidePick))"
            + " cut=\(Decide.agentRunRecommendationFloor) outcome=\(outcome)"
    }

    static func decisionNext(_ session: DecisionSession, after step: Decide.DecisionStep?) -> String {
        var after = session
        if let step { after.take(step) }
        return after.nextTask
    }

    func decisionResumePlan(_ session: DecisionSession, source: String) -> Decide.TurnPlan {
        decisionVoiced(session, move: "resume", .resume, session.voiceContext
                              + "\nThe person came back to this decision. Say so in a few words, then "
                              + Self.decisionNext(session, after: .resume), source: source)
    }

    func decisionClick() -> Decide.TurnPlan? {
        guard let session = board.decision, session.isPreparing, let click = DecisionIsland.click(turn.text) else { return nil }
        func voiced(_ step: Decide.DecisionStep?, _ task: String) -> Decide.TurnPlan {
            var made = decisionVoiced(session, move: "click", step, task, source: "click")
            made.planNotes.append("[canvas island-plan] decision judgment click=\(step?.traceName ?? "none")"
                                  + " probability=1 outcome=\(step?.traceName ?? "none")")
            return made
        }
        switch click {
        case .confirmCriteria:
            guard !session.criteriaConfirmed else { return voiced(nil, session.nextTask) }
            let step = Decide.DecisionStep.confirmCriteria
            return voiced(step, "The person confirmed the criteria. " + Self.decisionNext(session, after: step))
        case let .pick(id):
            return decisionPick(session, option: id, by: "person", source: "click")
        case .runOptions:
            return decisionRun(session, source: "click")
        case .whatIf:
            return decisionWhatIf(session, words: "", source: "click")
        case let .layer(id):
            return decisionLayer(session, id, source: "click")
        case .handOff:
            return decisionHandOff(session, source: "click")
        }
    }

    func decisionPick(_ session: DecisionSession, option id: String, by: String, source: String) -> Decide.TurnPlan {
        guard session.picked == nil else {
            return decisionVoiced(session, move: "pick", nil, "The person already picked. " + session.nextTask, source: source)
        }
        guard let option = session.option(id) else {
            return decisionVoiced(session, move: "pick", nil, "That option is not on the island. Ask which one, by letter.",
                                  source: source)
        }
        let step = Decide.DecisionStep.pick(option: option.id, by: by, words: heardWords.trimmingCharacters(in: .whitespacesAndNewlines))
        let fork = session.openedBy == .fork ? " Say that the pick goes back to the brainstorm as the person's decision." : ""
        return decisionVoiced(session, move: "pick", step,
                              "The person picked \(option.id), \(option.title)" + (by == "recommended" ? ", your recommendation" : "")
                              + ". Confirm it in a few words. Say that it gives up: \(option.givesUp) Say that it is in the"
                              + " decision log." + fork + " Then ask whether to hand it to an agent run.", source: source)
    }

    func decisionRun(_ session: DecisionSession, source: String) -> Decide.TurnPlan {
        guard board.capabilities.hasAgents else {
            return decisionVoiced(session, move: "run", nil, "This host cannot start an agent. Say so in one short line.",
                                  source: source)
        }
        guard session.runnable, session.options.contains(where: { !$0.experiment.isEmpty }) else {
            return decisionVoiced(session, move: "run", nil, "Say in one short line that no read-only run in the project"
                                  + " can measure these options, so the pick rests on the criteria.", source: source)
        }
        guard session.experiments.isEmpty, session.picked == nil else {
            return decisionVoiced(session, move: "run", nil, session.nextTask, source: source)
        }
        guard !board.workflowRunning, !board.workflowPending else {
            return decisionVoiced(session, move: "run", nil, "Another workflow is on this board. Say that the options"
                                  + " can run once it ends.", source: source)
        }
        return decisionVoiced(session, move: "run", .runOptions,
                              "The person said yes to running the options. Say in one sentence what this turn did with"
                              + " them; when they run, say that nothing in the project changes and the results land"
                              + " together in the table.", source: source)
    }

    func decisionWhatIf(_ session: DecisionSession, words: String, source: String) -> Decide.TurnPlan {
        guard let flip = session.flip else {
            return decisionVoiced(session, move: "what-if", nil, "Answer the what-if from the case and the table in one or"
                                  + " two sentences.", source: source)
        }
        let task = "Answer from where the answer changes: \(flip.condition)"
            + (flip.hasNumber ? " Say that the whiteboard shows the number that decides it, and that the person can ask"
               + " about another value." : "")
            + (words.isEmpty ? "" : " The person asked: \"\(words)\".")
        return decisionVoiced(session, move: "what-if", flip.hasNumber ? .whatIf(words) : nil, task, source: source)
    }

    func decisionLayer(_ session: DecisionSession, _ id: String?, source: String) -> Decide.TurnPlan {
        guard let id = id ?? session.nextLayer else {
            return decisionVoiced(session, move: "layer", nil, "Every layer is on the island. Say so in one short line.",
                                  source: source)
        }
        let task = id == "for-customer"
            ? "Say that the version for the customer is being written on the island. Then say its point in one sentence once it is there."
            : "Say that the evidence for each criterion is on the island now. Name the criterion with the weakest evidence in one sentence."
        return decisionVoiced(session, move: "layer", .layer(id), task, source: source)
    }

    /// The pick goes to an agent run, marked as the person's. Before the pick, the voice says what is missing.
    func decisionHandOff(_ session: DecisionSession, source: String) -> Decide.TurnPlan {
        guard board.capabilities.hasAgents else {
            return decisionVoiced(session, move: "hand-off", nil, "This host cannot start an agent. Say in one short line"
                                  + " that the pick stays on the board.", source: source)
        }
        guard let picked = session.picked.flatMap(session.option) else {
            return decisionVoiced(session, move: "hand-off", nil, "Nothing is picked yet. Say that the person picks first,"
                                  + " by voice or with a Pick button.", source: source)
        }
        return decisionVoiced(session, move: "hand-off", .handOff,
                              "The person asked to hand the pick, \(picked.id) \(picked.title), to an agent run. Say in one"
                              + " short line what this turn did with it.", source: source)
    }

    /// `nil` hands the turn to the usual rules.
    func decisionTurn() -> Decide.TurnPlan? {
        guard turn.source != .click, let session = board.decision, session.isLive, let answers,
              let move = answers.decideMove?.value else { return nil }
        let floor = Decide.agentRunRecommendationFloor
        guard (jevProbability(.decideMove, answers.decideMove) ?? 0) >= floor else { return nil }
        let words = heardWords.trimmingCharacters(in: .whitespacesAndNewlines)
        func voiced(_ step: Decide.DecisionStep?, _ task: String, budget: Decide.VoiceBudget = .short) -> Decide.TurnPlan {
            decisionVoiced(session, move: move.rawValue, step, task, budget: budget)
        }
        let picks: String? = {
            guard let choice = answers.decidePick, choice.value != JevAnswers.noneKey,
                  (jevProbability(.decidePick, choice) ?? 0) >= floor else { return nil }
            return choice.value
        }()
        if move != .cancel, move != .other, move != .handOff, !session.planReady {
            return voiced(nil, "The case and the options are still being prepared. Say so in one short line.",
                          budget: .oneAcknowledgingLine)
        }
        // A pick, a run of the options and a hand-off commit: only a request does them. Confirming criteria does not.
        let commits = [.pick, .runOptions, .handOff].contains(move)
            || (move == .takeRecommendation && session.phase != .criteria)
        if commits {
            let gate = requested("decision-" + move.rawValue)
            guard gate.acts else {
                var made = voiced(nil, "Answer what the person said in one or two sentences, from what this turn did."
                                  + " Then " + session.nextTask)
                made.held = TurnRecord.Outcome(part: "decision", state: "not-done",
                                               reason: "the person did not ask to \(move.rawValue); nothing was"
                                                   + " picked, run or handed off")
                made.planNotes.append(gate.note)
                return made
            }
        }
        switch move {
        case .pick:
            guard let picks else { return voiced(nil, "Ask which option the person picks, by letter.") }
            return decisionPick(session, option: picks, by: "person", source: "jev")
        case .takeRecommendation:
            switch session.phase {
            case .criteria:
                let step = Decide.DecisionStep.confirmCriteria
                return voiced(step, "The person confirmed the criteria. " + Self.decisionNext(session, after: step))
            case .compare, .results:
                guard !session.recommended.isEmpty else { return voiced(nil, session.nextTask) }
                return decisionPick(session, option: session.recommended, by: "recommended", source: "jev")
            case .picked:
                return decisionHandOff(session, source: "jev")
            case .running, .handedOff:
                return voiced(nil, session.nextTask, budget: .oneAcknowledgingLine)
            }
        case .runOptions:
            return decisionRun(session, source: "jev")
        case .changeCriteria:
            guard !words.isEmpty else { return nil }
            return voiced(.changeCriteria(words), "The person changed the criteria: \"\(words)\". Confirm the change in a"
                          + " few words, and say that the table and the recommendation are being written again.")
        case .whatIf:
            return decisionWhatIf(session, words: words, source: "jev")
        case .evidence:
            return decisionLayer(session, "evidence", source: "jev")
        case .forCustomer:
            return decisionLayer(session, "for-customer", source: "jev")
        case .deeper:
            return decisionLayer(session, nil, source: "jev")
        case .handOff:
            // Another pack's subject goes through the usual rules; the decision stays on the board.
            if let pick = skillPick, pick != PresentationSkill.normalisedID(decisionPack?.id ?? ""),
               pick != PresentationSkill.normalisedID(agentRunPack?.id ?? ""),
               pick != PresentationSkill.generalID {
                Trace.line("[canvas island-plan] decision hand-off skill=\(pick) outcome=usual-rules")
                return nil
            }
            return decisionHandOff(session, source: "jev")
        case .cancel:
            return voiced(.cancel, "The person dropped the decision. Say in a few words that nothing was picked.",
                          budget: .oneAcknowledgingLine)
        case .other:
            return nil
        }
    }

    // MARK: The brainstorm fork

    /// Added once, for the first open fork that needs evidence, when the decide pack exists.
    func withDecideForkOffer(_ made: Decide.TurnPlan, _ session: BrainstormSession) -> Decide.TurnPlan {
        guard decisionPack != nil, made.offer == nil,
              let fork = session.openForks.first(where: { $0.needs == "evidence" }) else { return made }
        var offered = made
        let asked = Decide.Line.decideFork
        offered.offer = Decide.Offer(asked: asked, kind: .decideFork(fork: fork.fork))
        offered.voiceTask = (made.voiceTask ?? "") + " Then name this open fork in a few words: \"\(fork.fork)\". Ask, in"
            + " these words: \(asked)"
        offered.planNotes.append("[canvas island-plan] decision fork offered needs=evidence fork_count="
                                 + "\(session.openForks.filter { $0.needs == "evidence" }.count)")
        return offered
    }

    /// Read before the live brainstorm, which would take a yes as an answer.
    func decideForkOfferFirst() -> Decide.TurnPlan? {
        guard turn.source != .click, let offer = board.pendingOffer, case .decideFork = offer.kind,
              let accepts = answers?.acceptsPendingOffer else { return nil }
        Trace.line("[canvas island-plan] decision fork reply accepts_pending_offer=\(String(format: "%.3f", accepts))"
                   + " cut=\(t.acceptsPendingOffer) outcome=\(acceptsOffer ? "decision(fork)" : "usual-rules")")
        guard acceptsOffer else { return nil }
        return accept(offer)
    }

    func decideForkAccepted(_ fork: String) -> Decide.TurnPlan? {
        guard !decisionLive else { return nil }
        var made = decisionOpenPlan(request: fork, by: .fork)
        made?.planNotes.append("[canvas island-plan] decision fork accepted outcome=decision(fork)")
        return made
    }
}
