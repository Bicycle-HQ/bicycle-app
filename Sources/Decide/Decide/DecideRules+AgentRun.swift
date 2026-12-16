import Foundation
import Base
import VoiceTurn

// Agent run pack: new work is prepared with the person before sending. Jev reads each reply; the app applies the step at staging, so a turn decided twice changes the session once.

extension Decide {
    /// How sure Jev must be that a reply at Go is the explain-back before it sends.
    public static let agentRunExplainBackFloor = 0.6
    public static let agentRunRecommendationFloor = 0.5
}

extension Decide.TurnRules {

    /// The pack that prepares agent work (subject `work-request`).
    var agentRunPack: PresentationSkill? {
        PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.workRequestSubject)
    }

    /// No gate here: the pick and the gate are the caller's.
    func agentRunOpenPlan(request words: String) -> Decide.TurnPlan? {
        guard let pack = agentRunPack else { return nil }
        let request = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { return nil }
        let changes = answers?.changesProject
        // The loop owns its opening reply too.
        var made = loopPlan(budget: .short)
        made.agentRun = .open(request: request)
        made.voiceTask = Self.agentRunOpenTask(pack)
        made.planNotes.append("[canvas island-plan] agent-run open skill=\(pack.tag)"
                              + " skill_pick=\(answers?.skill.map { "\($0.value)@\($0.confidence)" } ?? "none")"
                              + " changes_project=\(changes.map { String(format: "%.2f", $0) } ?? "unanswered")"
                              + " cut=\(t.changesProjectCut)")
        return made
    }

    static func agentRunOpenTask(_ pack: PresentationSkill) -> String {
        agentRunGoals(pack)
            + "\nThis turn opens the loop. Say the goal back in one sentence, in the person's own terms."
            + " Then say in a few words that a few short questions follow, each with your recommendation. Ask no"
            + " question yet: the first comes as soon as it is ready. Nothing is sent, so never say that work started."
    }

    /// `base`: a loop plan that already carries a drawing (a show move).
    func agentRunVoiced(_ run: AgentRunSession, move: String, _ step: Decide.AgentRunStep?, _ task: String,
                        budget: Decide.VoiceBudget = .short, base: Decide.TurnPlan? = nil) -> Decide.TurnPlan {
        var made = base ?? loopPlan(budget: budget)
        made.agentRun = step
        made.voiceTask = task
        made.planNotes.append(agentRunDecisionEvidence(outcome: step?.traceName ?? "none"))
        made.planNotes.append("[canvas island-plan] agent-run move=\(move)"
                              + " step=\(step?.traceName ?? "none") phase=\(run.phase.rawValue)"
                              + " asked=\(run.askedID ?? "none") open=\(run.openQuestions.count)")
        return made
    }

    private func agentRunDecisionEvidence(outcome: String) -> String {
        func probability(_ value: Double?) -> String { value.map { String(format: "%.3f", $0) } ?? "unanswered" }
        let recommendation = answers?.takesRecommendation
        let explainBack = answers?.agentRunMove.flatMap { $0.value == .explainBack ? $0.confidence : nil }
        return "[canvas island-plan] agent-run judgment"
            + " move=\(answers?.agentRunMove?.value.rawValue ?? "unanswered")"
            + " move_probability=\(probability(answers?.agentRunMove?.confidence))"
            + " takes_recommendation=\(probability(recommendation)) cut=\(Decide.agentRunRecommendationFloor)"
            + " recommendation_outcome=\((recommendation ?? 0) >= Decide.agentRunRecommendationFloor ? "take" : "own-answer")"
            + " explain_back_probability=\(probability(explainBack)) cut=\(Decide.agentRunExplainBackFloor)"
            + " outcome=\(outcome)"
    }

    func agentRunResumePlan(_ run: AgentRunSession) -> Decide.TurnPlan {
        var after = run
        after.paused = false
        return agentRunVoiced(run, move: "resume", .resume, after.voiceContext
                              + "\nThe person came back to this agent run. Say so in a few words, then "
                              + Self.agentRunPhaseTask(after))
    }

    /// A form press takes the same step as a spoken answer; typed text switches to self-fill. `nil`
    /// for presses that are not the run's.
    func agentRunClick(_ run: AgentRunSession, _ click: LoopClick) -> Decide.TurnPlan? {
        func voiced(_ step: Decide.AgentRunStep?, _ task: String,
                    budget: Decide.VoiceBudget = .oneAcknowledgingLine) -> Decide.TurnPlan {
            var made = agentRunVoiced(run, move: "click", step, task, budget: budget)
            made.planNotes.append("[canvas island-plan] agent-run judgment click=\(step?.traceName ?? "none")"
                                  + " probability=1 outcome=\(step?.traceName ?? "none")")
            return made
        }
        switch click {
        case let .answer(id, value):
            switch loopCardPress(run, id: id, value: value) {
            case .closed: return voiced(nil, LoopVoice.closed)
            case .emptyBox: return voiced(nil, LoopVoice.emptyBox)
            case let .answer(question, words, recommended, channel):
                // A clicked answer that says to stop or wait holds the loop.
                let wait = loopWaits(pack: "agent-run")
                if wait.fires {
                    let answer = LoopAnswer(id: id, words: words, recommended: recommended, channel: channel)
                    var made = voiced(.wait(answer), loopWaitTask(run, answer: answer))
                    made.planNotes.append(wait.note)
                    return made
                }
                let step = Decide.AgentRunStep.answer(question: id, words: words, recommended: recommended, channel: channel)
                var after = run
                after.record(id, words: words, recommended: recommended, via: channel)
                // The press closing the last open question speaks and holds "send it now?".
                let stop = loopSendOffer(pack: "agent-run", before: run, after: after,
                                         closedBy: channel == .typed ? "typed" : "click",
                                         request: run.goal.isEmpty ? run.request : run.goal)
                if stop.offer != nil {
                    let taken = after.question(id)?.answer ?? words
                    return holdingOffer(voiced(step, after.openQuestions.isEmpty
                                               ? LoopVoice.closedOnCard(question, taken: taken, typed: channel == .typed)
                                               : LoopVoice.enoughOnCard(question, taken: taken, typed: channel == .typed),
                                               budget: .short), stop)
                }
                guard let reply = loopCardAnswerTask(run, after: after, question, channel: channel, recommended: recommended,
                                                     then: Self.agentRunNextTask(after)) else {
                    return holdingOffer(silentLoopStep("agent-run", step.traceName, phase: run.phase.rawValue) {
                        $0.agentRun = step
                    }, stop)
                }
                return holdingOffer(voiced(step, reply.task, budget: reply.budget), stop)
            }
        case .go:
            guard run.planReady else {
                return voiced(nil, "The plan is still being prepared. Say so in one short line; nothing is sent yet.")
            }
            guard [.understand, .sharpen, .shape].contains(run.phase) else {
                return voiced(nil, "The questions are already settled. Say so in one short line.")
            }
            return voiced(.go(from: run.phase), LoopVoice.go(run, pressed: true) + run.goTask, budget: .short)
        case .send:
            // Send the brief, in any phase.
            return agentRunSend(run, said: "", move: "click",
                                line: loopSendReading(pack: "agent-run", key: .agentRunMove,
                                                      option: JevAnswers.AgentRunMove.go.rawValue, click: true).line)
        case .approach, .approve, .build:
            return nil
        }
    }

    /// The voice says one short line and stops asking; the form stays.
    func agentRunFillMyself() -> Decide.TurnPlan? {
        guard turn.source != .click, let run = board.agentRun, run.isLive, !run.selfFill,
              run.phase == .sharpen || run.phase == .understand,
              AgentRunSession.fillsItself(heardWords) else { return nil }
        return agentRunVoiced(run, move: "fill-myself", .fillMyself,
                              LoopVoice.selfFillStart("The person said they will answer on the card"),
                              budget: .oneAcknowledgingLine)
    }

    /// A yes to an offer made after the run's last question answers that offer, not the run.
    func agentRunOfferFirst() -> Decide.TurnPlan? {
        guard let run = board.agentRun, run.isLive, let offer = board.pendingOffer,
              let heldAt = board.pendingOfferHeldAt, heldAt > run.askedAt, acceptsOffer else { return nil }
        return accept(offer)
    }

    /// New work during preparation is never sent from here: the voice asks whether to drop this run, held as `dropLoopForWork`.
    func agentRunOtherWork(_ run: AgentRunSession) -> Decide.TurnPlan {
        let words = heardWords.trimmingCharacters(in: .whitespacesAndNewlines)
        if words.isEmpty {
            return agentRunVoiced(run, move: "other-work", nil,
                                  "The person asked for other work while this agent run is prepared. Say in a few"
                                  + " words that you are keeping the current run, and that they can drop it first by"
                                  + " saying so. Nothing is sent.", budget: .oneAcknowledgingLine)
        }
        var made = agentRunVoiced(run, move: "other-work", .otherWork(request: words),
                                  "The person asked for other work while this agent run is still being prepared:"
                                  + " \"\(words)\". Ask them in one short line whether to drop the current run and"
                                  + " start on this instead, or keep the current one. Nothing is sent.")
        made.offer = dropLoopOffer(pack: "agent-run", request: words)
        made.planNotes.append("[canvas island-plan] agent-run other-work offer=drop_loop_for_work:agent-run"
                              + " pending_before=\(run.pendingRequest == nil ? "none" : "set") held=on-reply"
                              + " outcome=asked-drop-or-keep")
        return made
    }

    /// Read in the loop's four layers (`LoopTurnReading`). `nil` hands the turn to the usual rules.
    func agentRunTurn() -> Decide.TurnPlan? {
        // L1: structural checks only.
        guard turn.source != .click, let run = board.agentRun, run.isLive, let answers,
              let chosen = answers.agentRunMove else { return nil }
        var reading = LoopTurnReading(pack: "agent-run")
        if loopStops {
            reading.control = .stop
            reading.detail("control_kind", "stop@\(Self.p(answers.controlKind?.confidence))")
            return loopTurnNoted(nil, reading)
        }
        let asked = loopAsked(run)
        // An answer to an asked question, or one Jev names (an answered one included), clears at the loop answer cut.
        let answerable = asked != nil || loopNamedQuestion(run).question != nil
        // L3: one owner, `agent_run_move`.
        let move = loopMove(.agentRunMove, chosen: chosen.value.rawValue, confidence: chosen.confidence) { option, p in
            if option == JevAnswers.AgentRunMove.answer.rawValue, answerable, p >= t.loopAnswer { return true }
            return option == chosen.value.rawValue && chosen.confidence >= t.choiceConfidenceFloor
        }
        reading.probability = move.probability
        let action = move.option.flatMap(JevAnswers.AgentRunMove.init(rawValue:))
        let wait = loopWaits(pack: "agent-run")
        if wait.fires {
            reading.control = .wait
            reading.action = "wait"
            reading.probability = answers.saysWait
            return loopTurnNoted(agentRunWait(run, answering: action == .answer, &reading), reading)
        }
        guard let action else {
            reading.action = "ask"
            reading.detail("top", move.top ?? "none")
            reading.detail("floor", "confidence>=\(t.choiceConfidenceFloor)")
            var made = agentRunVoiced(run, move: "ask", nil, LoopVoice.unsure(asked ?? run.nextQuestion),
                                      budget: .oneAcknowledgingLine)
            made.planNotes.append(wait.note)
            return loopTurnNoted(made, reading)
        }
        reading.action = action.rawValue
        // L4: the action's handler, which reads only its own details.
        var made = agentRunHandlers[action]?(self, run, &reading)
        made?.planNotes.append(wait.note)
        return loopTurnNoted(made, reading)
    }

    typealias AgentRunHandler = (Decide.TurnRules, AgentRunSession, inout LoopTurnReading) -> Decide.TurnPlan?

    /// One `agent_run_move` option, one handler; each sees only its own details and no handler changes another's.
    var agentRunHandlers: [JevAnswers.AgentRunMove: AgentRunHandler] {
        [
            .answer: { $0.agentRunAnswer($1, &$2) },
            .go: { $0.agentRunGo($1, &$2) },
            .explainBack: { $0.agentRunExplainBack($1, &$2) },
            .stressTest: { $0.agentRunStressTest($1, &$2) },
            .park: { $0.agentRunPark($1, &$2) },
            .aside: { $0.agentRunAside($1, &$2) },
            .show: { $0.agentRunShow($1, &$2) },
            .checkIn: { $0.agentRunCheckIn($1, &$2) },
            .adds: { $0.agentRunAdds($1, &$2) },
            .cancel: { $0.agentRunCancel($1, &$2) },
            .other: { $0.agentRunOther($1, &$2) },
        ]
    }

    private var agentRunWords: String { heardWords.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func agentRunMoveVoiced(_ run: AgentRunSession, _ reading: LoopTurnReading, _ step: Decide.AgentRunStep?,
                                    _ task: String, budget: Decide.VoiceBudget = .short,
                                    base: Decide.TurnPlan? = nil) -> Decide.TurnPlan {
        agentRunVoiced(run, move: reading.action, step, task, budget: budget, base: base)
    }

    /// At Go the person is asked to say back what the agent will do.
    private func agentRunAskSayBack(_ run: AgentRunSession, _ reading: LoopTurnReading) -> Decide.TurnPlan {
        agentRunMoveVoiced(run, reading, nil, "Nothing is sent yet. Ask the person, in one short line, to say back in one"
                           + " sentence what the agent will do, or to say go.", budget: .oneAcknowledgingLine)
    }

    /// An answer in the same words is kept; the loop asks nothing until the person speaks or clicks again.
    func agentRunWait(_ run: AgentRunSession, answering: Bool, _ reading: inout LoopTurnReading) -> Decide.TurnPlan {
        let named = loopNamedQuestion(run)
        let target = (named.question.flatMap { $0.isOpen ? $0 : nil }) ?? loopOpen(run, run.askedID) ?? loopAsked(run)
        let answer = answering && run.planReady
            ? target.map { LoopAnswer(id: $0.id, words: agentRunWords, recommended: loopRecommended) } : nil
        reading.detail("kept", answer?.id ?? "none")
        return agentRunVoiced(run, move: "wait", .wait(answer), loopWaitTask(run, answer: answer),
                              budget: .oneAcknowledgingLine)
    }

    /// `also_sends`: the answer is recorded, then the brief is sent.
    func agentRunAnswer(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        // At Go an answer never sends.
        if run.phase == .dispatch { return agentRunAskSayBack(run, reading) }
        guard run.planReady else {
            reading.detail("plan", "not-ready")
            return agentRunMoveVoiced(run, reading, nil, "The questions are still being prepared. Say so in one short line.",
                                      budget: .oneAcknowledgingLine)
        }
        let words = agentRunWords
        let named = loopNamedQuestion(run)
        reading.detail("answers_question", named.note)
        let recommended = loopRecommended
        reading.detail("takes_recommendation", "\(Self.p(answers?.takesRecommendation))")
        let alsoSends = (answers?.alsoSends ?? 0) >= t.loopSend
        reading.detail("also_sends", "\(Self.p(answers?.alsoSends))")
        // Words naming an answered question change its card answer: the card shows both and asks which one stands.
        if let restated = named.question.flatMap({ !$0.isOpen && !words.isEmpty ? $0 : nil }) {
            reading.detail("restated", "later")
            return agentRunMoveVoiced(run, reading, .later(question: restated.id, words: words),
                                      LoopVoice.later(restated, words: words))
        }
        let target = (named.question.flatMap { $0.isOpen ? $0 : nil }) ?? loopOpen(run, run.askedID) ?? loopAsked(run)
        guard let target else {
            // At Shape the voice asked whether to send now: only a request sends.
            reading.detail("question", run.phase == .shape ? "send-now" : "none")
            if run.phase == .shape {
                return agentRunSend(run, said: "", move: reading.action,
                                    line: "[canvas island-plan] loop send pack=agent-run source=jev phase=shape")
            }
            return agentRunMoveVoiced(run, reading, nil, "No question is open now. Say so in one short line. "
                                      + Self.agentRunNextTask(run))
        }
        reading.detail("question", target.id)
        let step = Decide.AgentRunStep.answer(question: target.id, words: words, recommended: recommended)
        var after = run
        after.record(target.id, words: words, recommended: recommended, via: .voice)
        let sendAsked = alsoSends && requested("agent-run-send").acts
        if alsoSends { reading.detail("act", sendAsked ? "act" : "held") }
        if sendAsked {
            // Two asks in one sentence record the answer, then send.
            reading.detail("then", "send")
            var made = agentRunSend(after, said: "", move: reading.action,
                                    line: "[canvas island-plan] loop send pack=agent-run source=jev also_sends="
                                        + "\(Self.p(answers?.alsoSends)) cut=\(t.loopSend)")
            made.agentRunFirst = step
            return made
        }
        let taken = after.question(target.id)?.answer ?? target.recommended
        // The answer closing the last open question asks whether to send and holds that question.
        let stop = loopSendOffer(pack: "agent-run", before: run, after: after, closedBy: "voice",
                                    request: run.goal.isEmpty ? run.request : run.goal)
        let made = agentRunMoveVoiced(run, reading, step, LoopVoice.answered(
            target, taken: taken, recommended: recommended,
            then: stop.offer != nil ? Self.loopOfferTask(after) : Self.agentRunNextTask(after)))
        return holdingOffer(made, stop)
    }

    /// Sends in every phase at `t.loopSend`; under it nothing is sent. Open questions take Bicycle's picks.
    func agentRunGo(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let send = loopSendReading(pack: "agent-run", key: .agentRunMove,
                                   option: JevAnswers.AgentRunMove.go.rawValue, click: false)
        reading.detail("send_cut", "\(t.loopSend)")
        reading.detail("open", "\(run.openQuestions.count)")
        reading.detail("takes_recommendation", "\(Self.p(answers?.takesRecommendation))")
        guard send.sends else {
            var made = agentRunMoveVoiced(run, reading, nil, LoopVoice.sendUnsure(loopOpen(run, run.askedID)),
                                          budget: .oneAcknowledgingLine)
            made.planNotes.append(send.line + " outcome=under-cut")
            return made
        }
        return agentRunSend(run, said: "", move: reading.action, line: send.line)
    }

    /// A sure explain-back at Go (`agentRunExplainBackFloor`) sends the brief with the person's words.
    func agentRunExplainBack(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        reading.detail("phase", run.phase.rawValue)
        guard run.phase == .dispatch else { return nil }
        let words = agentRunWords
        let confidence = answers?.agentRunMove?.confidence ?? 0
        reading.detail("explain_back_cut", "\(Decide.agentRunExplainBackFloor)")
        guard confidence >= Decide.agentRunExplainBackFloor, !words.isEmpty else { return agentRunAskSayBack(run, reading) }
        return agentRunSend(run, said: words, move: reading.action,
                            line: "[canvas island-plan] loop send pack=agent-run source=jev"
                                + " explain_back=\(Self.p(confidence)) cut=\(Decide.agentRunExplainBackFloor)")
    }

    func agentRunPark(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let named = loopNamedQuestion(run)
        reading.detail("answers_question", named.note)
        guard let target = (named.question.flatMap { $0.isOpen ? $0 : nil }) ?? loopOpen(run, run.askedID) else { return nil }
        reading.detail("question", target.id)
        var after = run
        after.park(target.id)
        let stop = loopSendOffer(pack: "agent-run", before: run, after: after, closedBy: "park",
                                    request: run.goal.isEmpty ? run.request : run.goal)
        let made = agentRunMoveVoiced(run, reading, .park(question: target.id), LoopVoice.parked(
            target, then: stop.offer != nil ? Self.loopOfferTask(after) : Self.agentRunNextTask(after)))
        return holdingOffer(made, stop)
    }

    func agentRunAside(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let words = agentRunWords
        guard !words.isEmpty else { return nil }
        return agentRunMoveVoiced(run, reading, .parkIdea(words), LoopVoice.parkedIdea(words, current: loopOpen(run, run.askedID)))
    }

    /// Drawn, never parked.
    func agentRunShow(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let words = agentRunWords
        guard !words.isEmpty else { return nil }
        let shown = loopShow(run, islandID: run.islandID, intent: run.goal.isEmpty ? run.request : run.goal,
                             words: words, &reading)
        return agentRunMoveVoiced(run, reading, nil, shown.voiceTask ?? "", base: shown)
    }

    func agentRunCheckIn(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        if run.waiting { return agentRunResumeAfterWait(run, &reading) }
        return agentRunMoveVoiced(run, reading, nil, loopCheckInTask(run))
    }

    private func agentRunResumeAfterWait(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan {
        reading.detail("waiting", "resume")
        var after = run
        after.waiting = false
        after.advance()
        return agentRunMoveVoiced(run, reading, .resume, "The person is back after asking to wait. "
                                  + Self.agentRunNextTask(after))
    }

    func agentRunStressTest(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        var after = run
        after.stressTest = true
        return agentRunMoveVoiced(run, reading, .stressTest, "The person asked you to stress-test the plan. There is no"
                                  + " question limit now: ask every question that changes the build, one at a time. "
                                  + Self.agentRunNextTask(after))
    }

    func agentRunAdds(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let words = agentRunWords
        guard !words.isEmpty else { return nil }
        if run.phase == .dispatch {
            return agentRunMoveVoiced(run, reading, .note(words), "The person added to the work: \"\(words)\". Confirm in a"
                                      + " few words that it goes into the brief. Then ask again for their one-sentence"
                                      + " summary of what the agent will do, or for go. Nothing is sent yet.")
        }
        let target = loopOpen(run, run.askedID) ?? loopAsked(run)
        let again = target.map { " Then ask the open question again, briefly: \($0.ask) Recommended: \($0.recommended)" } ?? ""
        return agentRunMoveVoiced(run, reading, .note(words), "The person added to the work: \"\(words)\". Confirm in a few"
                                  + " words that it goes into the brief." + again)
    }

    func agentRunCancel(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        // Dropping this run opens the pending work's own loop.
        if let pending = run.pendingRequest, let pack = agentRunPack {
            reading.detail("for", "pending-work")
            return agentRunMoveVoiced(run, reading, .replace(request: pending), "The person dropped the current agent run,"
                                      + " with nothing sent, for the new work: \"\(pending)\". Say in a few words that the"
                                      + " current run is dropped. " + Self.agentRunOpenTask(pack))
        }
        return agentRunMoveVoiced(run, reading, .cancel, "The person dropped the work. Say in a few words that nothing was"
                                  + " sent.", budget: .oneAcknowledgingLine)
    }

    /// After a wait it picks the loop up. New work is never sent while the run is prepared; only a change request is held.
    func agentRunOther(_ run: AgentRunSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        if run.waiting { return agentRunResumeAfterWait(run, &reading) }
        guard let pick = skillPick, let pack = agentRunPack, PresentationSkill.normalisedID(pack.id) == pick else {
            reading.detail("skill", skillPick ?? "none")
            return nil
        }
        let changes = answers?.changesProject
        reading.detail("changes_project", "\(Self.p(changes))")
        if let changes, changes < t.changesProjectCut {
            reading.detail("held", "no")
            return nil
        }
        reading.detail("held", "yes")
        return agentRunOtherWork(run)
    }

    /// Sends from any phase; open questions take Bicycle's picks; with no plan or folder it waits.
    /// Only a press, a yes to the held send or a request sends.
    func agentRunSend(_ run: AgentRunSession, said: String, move: String, line: String) -> Decide.TurnPlan {
        if !["click", "offer-yes", JevAnswers.AgentRunMove.explainBack.rawValue].contains(move) {
            let gate = requested("agent-run-send")
            guard gate.acts else {
                var made = loopSendHeld(pack: "agent-run", run, request: run.goal.isEmpty ? run.request : run.goal,
                                        note: gate.note) { agentRunVoiced(run, move: move, nil, $0) }
                made.planNotes.append(line + " outcome=held")
                return made
            }
        }
        switch loopSendKind(run) {
        case .whenReady:
            var made = agentRunVoiced(run, move: move, .sendPending, LoopVoice.sendWhenReady, budget: .oneAcknowledgingLine)
            made.planNotes.append(line + " outcome=when-ready")
            return made
        case let .asksFirst(first):
            var made = agentRunVoiced(run, move: move, .sendPending, LoopVoice.asksFirst(first), budget: .oneAcknowledgingLine)
            made.planNotes.append(line + " outcome=asks-first question=\(first.id)")
            return made
        case let .now(picks):
            var sent = run
            sent.takeAllForSend()
            sent.explainBack = said
            // The brief doc as the person sees it, edits included, goes as it stands.
            let brief = AgentRunDoc.sending(sent, said: heardWords)
            var ref = newRequest(brief: brief)
            ref.usesNotepad = wordsUseNotepad
            ref.notepadOutput = wordsNameNotepadAsOutput
            ref.taskSpecified = 1
            ref.detailedBrief = 0
            var made = plan(.work(ref), pieces: [], budget: .none, actions: [.dispatch(ref)])
            made.agentRun = .dispatched(explainBack: said)
            // The sending turn is often only "go"; the task is named from the work.
            made.taskInstruction = run.goal.isEmpty ? run.request : run.goal
            made.pieces.append(voice())
            made.voiceBudget = .short
            made.loopSpeaks = true
            made.voiceTask = LoopVoice.sent
            made.planNotes.append(line + " outcome=send picks=\(picks.count)"
                                  + " brief_review=as-stated detailed_brief_not_read=\(Self.p(answers?.detailedBrief))")
            made.planNotes.append(agentRunDecisionEvidence(outcome: "dispatch"))
            made.planNotes.append("[canvas island-plan] agent-run dispatch phase=\(run.phase.rawValue)"
                                  + " explain_back=\(said.isEmpty ? "none" : "\(said.count)ch") brief=\(brief.count)ch"
                                  + " decisions=\(sent.decisions.count) picks=\(picks.count)"
                                  + " builder_check=\(run.builderCheck.status.rawValue)"
                                  + " parts=\(run.shownParts.count) steps=\(run.steps.count)")
            return made
        }
    }

    /// Ask the next open question, or whether to send the brief now.
    static func agentRunNextTask(_ run: AgentRunSession) -> String {
        LoopVoice.next(run, otherwise: LoopVoice.askToSend)
    }

    static func agentRunPhaseTask(_ run: AgentRunSession) -> String {
        switch run.phase {
        case .dispatch: return run.goTask
        case .understand where !run.planReady: return "say the questions are still being prepared."
        default: return agentRunNextTask(run)
        }
    }

    /// The pack's `voice.md` goals, as goals, not lines.
    static func agentRunGoals(_ pack: PresentationSkill) -> String {
        "Presentation skill \(pack.tag). Goals for you, not lines to read out:\n"
            + pack.voiceGoals.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
