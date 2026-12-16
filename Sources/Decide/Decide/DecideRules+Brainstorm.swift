import Foundation
import Base
import VoiceTurn

// Brainstorm pack: agent-run work routes on `agent_can_start`. The final call's answers decide the
// step; a pause plan's step is applied once per turn by staging.

extension Decide.TurnRules {

    var brainstormPack: PresentationSkill? {
        PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.brainstormSubject)
    }

    /// The two answers to "brainstorm or one-shot?", for `offer_choice`.
    public static let brainstormOrOneShotOptions: [JevAnswers.Option] = [
        JevAnswers.Option(key: "brainstorm", label: "Brainstorm it on the board first, with questions"),
        JevAnswers.Option(key: "one_shot", label: "Have an agent do it now, with no brainstorm"),
    ]

    /// A loop with the person is live on the board: an agent run being
    /// prepared, or a brainstorm.
    var loopLive: Bool { board.agentRun?.isLive == true || board.brainstorm?.isLive == true }

    /// Jev's probability of `option` for `key`, else the choice's confidence when probabilities
    /// were not kept.
    func jevProbability<V: RawRepresentable<String>>(_ key: JevAnswers.Key, _ choice: JevAnswers.Choice<V>?) -> Double? {
        guard let choice else { return nil }
        return answers?.probabilities[key.rawValue]?[choice.value.rawValue] ?? choice.confidence
    }

    func jevProbability(_ key: JevAnswers.Key, _ choice: JevAnswers.Choice<String>?) -> Double? {
        guard let choice else { return nil }
        return answers?.probabilities[key.rawValue]?[choice.value] ?? choice.confidence
    }

    static func p(_ value: Double?) -> String { value.map { String(format: "%.3f", $0) } ?? "unanswered" }

    // MARK: Opening

    func workRouteLine(_ outcome: String) -> String {
        "[canvas island-plan] work-route agent_can_start=\(Self.p(answers?.agentCanStart))"
            + " ask_cut=\(t.agentStartsAsk) act_cut=\(t.agentStartsAct)"
            + " skill=\(answers?.skill.map { "\($0.value)@\(String(format: "%.2f", $0.confidence))" } ?? "none")"
            + " outcome=\(outcome)"
    }

    func brainstormOpenPlan(request: String? = nil, by: BrainstormSession.OpenedBy,
                            outcome: String) -> Decide.TurnPlan? {
        guard let pack = brainstormPack else { return nil }
        let words = (request ?? heardWords).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        // The loop owns its opening reply too (no generic "where it is").
        var made = loopPlan(budget: .short)
        // Work that changes a project gets a builder check, so a board with no project folder asks for one first.
        let buildsProject = by != .explicit || (answers?.changesProject).map { $0 >= t.changesProjectCut } ?? true
        made.brainstorm = .open(request: words, by: by, buildsProject: buildsProject)
        made.voiceTask = Self.brainstormOpenTask(pack)
        made.planNotes.append(workRouteLine(outcome))
        return made
    }

    static func brainstormOpenTask(_ pack: PresentationSkill) -> String {
        brainstormGoals(pack)
            + "\nThis turn opens the brainstorm. Say back what the person wants in one sentence, in their own"
            + " terms. Then say in a few words that you look at what is there first, then ask a few short questions,"
            + " each with your recommendation. Ask no question yet: the first comes as soon as it is ready. Nothing is"
            + " built, so never say that work started."
    }

    static func brainstormGoals(_ pack: PresentationSkill) -> String {
        "Presentation skill \(pack.tag). Goals for you, not lines to read out:\n"
            + pack.voiceGoals.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: The offer

    /// Jev's `offer_choice` picks one at the pick floor; a bare yes or no pick asks again; another subject goes on as usual.
    func brainstormOfferAnswer() -> Decide.TurnPlan? {
        guard turn.source != .click, case let .brainstormOrOneShot(request)? = board.pendingOffer?.kind,
              let answers else { return nil }
        // Jev writes `one-shot` or `one_shot`; normalised like skill ids so both count.
        let key = answers.offerChoice.map { PresentationSkill.normalisedID($0.value) }
        let probability = jevProbability(.offerChoice, answers.offerChoice)
        let floor = Decide.agentRunRecommendationFloor
        func logged(_ outcome: String, _ made: Decide.TurnPlan) -> Decide.TurnPlan {
            var made = made
            made.planNotes.append("[canvas island-plan] brainstorm-or-one-shot choice=\(key ?? "unanswered")@\(Self.p(probability))"
                                  + " cut=\(floor) outcome=\(outcome)")
            return made
        }
        if let key, (probability ?? 0) >= floor, let made = brainstormOrOneShotChosen(key, request: request) {
            return logged(key == PresentationSkill.normalisedID("brainstorm") ? "brainstorm" : "one-shot", made)
        }
        guard repliesToOffer else {
            Trace.line("[canvas island-plan] brainstorm-or-one-shot choice=\(key ?? "unanswered") turn_kind_answer_to_offer="
                       + "\(Self.p(turnKindShare([.answerToOffer]))) cut=\(t.choiceConfidenceFloor) outcome=other-turn")
            return nil
        }
        let asked = Decide.Line.brainstormOrOneShotAgain
        return logged("ask-again", said(asked, offer: Decide.Offer(asked: asked, kind: .brainstormOrOneShot(request: request))))
    }

    /// Brainstorm or one shot, as picked. A press and a reply in words both land here.
    func brainstormOrOneShotChosen(_ key: String, request: String) -> Decide.TurnPlan? {
        switch PresentationSkill.normalisedID(key) {
        case PresentationSkill.normalisedID("brainstorm"):
            brainstormOpenPlan(request: request, by: .offer, outcome: "brainstorm").map { answering(.accept, $0) }
        case PresentationSkill.normalisedID("one_shot"):
            agentRunOpenPlan(request: request).map { answering(.accept, $0) }
        default:
            nil
        }
    }

    // MARK: The loop

    /// `base`: a loop plan that already carries a drawing (a show move).
    func brainstormVoiced(_ session: BrainstormSession, move: String, _ step: Decide.BrainstormStep?, _ task: String,
                          source: String = "jev", budget: Decide.VoiceBudget = .short,
                          base: Decide.TurnPlan? = nil) -> Decide.TurnPlan {
        var made = base ?? loopPlan(budget: budget)
        made.brainstorm = step
        made.voiceTask = task
        if source == "jev" { made.planNotes.append(brainstormEvidence(outcome: step?.traceName ?? "none")) }
        made.planNotes.append("[canvas island-plan] brainstorm move=\(move) step=\(step?.traceName ?? "none")"
                              + " phase=\(session.phase.rawValue) asked=\(session.askedID ?? "none")"
                              + " open=\(session.openQuestions.count) source=\(source)")
        return made
    }

    func brainstormEvidence(outcome: String) -> String {
        let move = answers?.brainstormMove
        let pick = answers?.brainstormPick
        let approve = answers?.probabilities[JevAnswers.Key.brainstormMove.rawValue]?[JevAnswers.BrainstormMove.approve.rawValue]
        return "[canvas island-plan] brainstorm judgment move=\(move?.value.rawValue ?? "unanswered")"
            + " move_probability=\(Self.p(jevProbability(.brainstormMove, move)))"
            + " pick=\(pick.map { "\($0.value)@\(Self.p(jevProbability(.brainstormPick, $0)))" } ?? "unanswered")"
            + " pick_cut=\(Decide.agentRunRecommendationFloor)"
            + " takes_recommendation=\(Self.p(answers?.takesRecommendation)) cut=\(Decide.agentRunRecommendationFloor)"
            + " approve_probability=\(Self.p(approve)) approve_cut=\(t.brainstormApprove)"
            + " outcome=\(outcome)"
    }

    static func brainstormNext(_ session: BrainstormSession, after step: Decide.BrainstormStep?) -> String {
        var after = session
        if let step { after.take(step) }
        return after.nextTask
    }

    /// A step that stops the questions holds "send it to a background agent now?"; a yes writes the
    /// doc and sends it. No agents, no offer.
    func brainstormStopOffer(_ session: BrainstormSession, after: BrainstormSession, closedBy: String) -> LoopStop {
        guard board.capabilities.hasAgents, session.phase == .frontier, after.phase == .frontier else {
            return LoopStop(offer: nil, notes: [])
        }
        let stop = loopSendOffer(pack: "brainstorm", before: session, after: after, closedBy: closedBy,
                                 request: session.saidBack.isEmpty ? session.request : session.saidBack)
        // "No question left" waits for the refill this answer starts (`offerSendAfterRefill`); Jev's "enough" and the cap are offered now.
        guard stop.offer != nil, stop.reason == "no-question-left" else { return stop }
        let enough = loopEnoughReading(pack: "brainstorm", after: after)
        // Jev's enough read on this turn is not lost to the deferral.
        if after.answeredCount >= after.enoughAfter, let p = enough.pEnough, p > t.loopEnoughCut {
            return LoopStop(offer: stop.offer, notes: [
                enough.line(outcome: "offer-send", reason: "over-cut"),
                "[canvas island-plan] loop last-answer pack=brainstorm closed_by=\(closedBy) stop=over-cut"
                    + " offer=send_loop_brief:brainstorm held=on-reply outcome=asked-to-send",
            ], reason: "over-cut")
        }
        return LoopStop(offer: nil, notes: [
            enough.line(outcome: "deferred", reason: "no-question-left-refill-due"),
            "[canvas island-plan] loop last-answer pack=brainstorm closed_by=\(closedBy) stop=no-question-left"
                + " offer=none held=after-refill outcome=deferred",
        ], reason: stop.reason, deferred: true)
    }

    func brainstormResumePlan(_ session: BrainstormSession) -> Decide.TurnPlan {
        brainstormVoiced(session, move: "resume", .resume, session.voiceContext
                                + "\nThe person came back to this brainstorm. Say so in a few words, then "
                                + Self.brainstormNext(session, after: .resume))
    }

    /// A press on the brainstorm card or doc, read with no Jev. A field's answer takes the loop's one answer path.
    func brainstormClick(_ session: BrainstormSession, _ click: LoopClick) -> Decide.TurnPlan {
        func voiced(_ step: Decide.BrainstormStep?, _ task: String,
                    budget: Decide.VoiceBudget = .short) -> Decide.TurnPlan {
            var made = brainstormVoiced(session, move: "click", step, task, source: "click", budget: budget)
            made.planNotes.append("[canvas island-plan] brainstorm judgment click=\(step?.traceName ?? "none")"
                                  + " probability=1 outcome=\(step?.traceName ?? "none")")
            return made
        }
        switch click {
        case let .answer(id, value):
            switch loopCardPress(session, id: id, value: value) {
            case .closed: return voiced(nil, LoopVoice.closed, budget: .oneAcknowledgingLine)
            case .emptyBox: return voiced(nil, LoopVoice.emptyBox, budget: .oneAcknowledgingLine)
            case let .answer(question, words, recommended, channel):
                // A clicked answer that says stop or wait holds the loop.
                let wait = loopWaits(pack: "brainstorm")
                if wait.fires {
                    let answer = LoopAnswer(id: id, words: words, recommended: recommended, channel: channel)
                    var made = voiced(.wait(answer), loopWaitTask(session, answer: answer), budget: .oneAcknowledgingLine)
                    made.planNotes.append(wait.note)
                    return made
                }
                let step = Decide.BrainstormStep.answer(question: id, words: words, recommended: recommended,
                                                        channel: channel)
                var after = session
                after.take(step)
                // The press that stops the questions speaks and holds "send it now?".
                let stop = brainstormStopOffer(session, after: after, closedBy: channel == .typed ? "typed" : "click")
                if stop.deferred {
                    let taken = after.question(id)?.answer ?? words
                    return holdingOffer(voiced(step, LoopVoice.lastAnsweredRefilling(question, taken: taken, spoken: false)),
                                        stop)
                }
                if stop.offer != nil {
                    let taken = after.question(id)?.answer ?? words
                    return holdingOffer(voiced(step, after.openQuestions.isEmpty
                                               ? LoopVoice.closedOnCard(question, taken: taken, typed: channel == .typed)
                                               : LoopVoice.enoughOnCard(question, taken: taken, typed: channel == .typed)),
                                        stop)
                }
                guard let reply = loopCardAnswerTask(session, after: after, question, channel: channel,
                                                     recommended: recommended, then: after.nextTask) else {
                    return holdingOffer(silentLoopStep("brainstorm", step.traceName, phase: session.phase.rawValue) {
                        $0.brainstorm = step
                    }, stop)
                }
                return holdingOffer(voiced(step, reply.task, budget: reply.budget), stop)
            }
        case .go:
            guard session.planReady, session.isAsking else {
                return voiced(nil, "The questions are not open on the card now. Say so in one short line. "
                              + session.nextTask, budget: .oneAcknowledgingLine)
            }
            var after = session
            after.take(.go)
            let stop = brainstormStopOffer(session, after: after, closedBy: "go")
            return holdingOffer(voiced(.go, LoopVoice.go(session, pressed: true)
                                       + (stop.offer != nil ? Self.loopOfferTask(after) : Self.brainstormNext(session, after: .go))),
                                stop)
        case let .approach(id):
            guard let approach = session.approach(id), session.phase == .approaches || session.phase == .draft else {
                return voiced(nil, "That approach is not open now. Say so in one short line.")
            }
            let step = Decide.BrainstormStep.pickApproach(id)
            return withDecideForkOffer(voiced(step, "The person picked the approach \"\(approach.title)\". Confirm it in"
                                              + " a few words, and say that you are writing the design doc on the board now."),
                                       session)
        case .approve:
            // Before the draft, approving takes the picks for what is open and starts the run, as Send the brief does.
            if session.planReady, [.why, .frontier, .playback, .approaches].contains(session.phase) {
                return brainstormSend(session, by: "click",
                                      line: "[canvas island-plan] brainstorm approve before draft phase=\(session.phase.rawValue)")
            }
            guard [.draft, .check, .approval].contains(session.phase) else {
                return voiced(nil, session.phase == .approved || session.phase == .handedOff
                              ? "The design doc is already approved. Say so in one short line."
                              : "The design doc is not written yet. Say so in one short line. "
                                + Self.brainstormNext(session, after: nil))
            }
            return voiced(brainstormApproveStep(by: "click"), brainstormApprovedTask)
        case .build, .send:
            // Send the brief, and the doc's Build button, send now in any phase.
            return brainstormSend(session, by: "click",
                                  line: loopSendReading(pack: "brainstorm", key: .brainstormMove,
                                                        option: JevAnswers.BrainstormMove.send.rawValue, click: true).line)
        }
    }

    /// One explicit approval starts the agent run with the design as its brief. A host with no agents only approves.
    func brainstormApproveStep(by: String) -> Decide.BrainstormStep {
        .approve(by: by, build: board.capabilities.hasAgents)
    }

    /// Whether it was saved and sent comes from the turn's outcomes.
    var brainstormApprovedTask: String {
        "The person approved the design doc. Say in one short line what this turn did with it."
    }

    /// Sends now in any phase; open questions take Bicycle's picks. With no plan or project folder
    /// yet, it goes once it can. `voice` sends only on a request.
    func brainstormSend(_ session: BrainstormSession, by: String, line: String) -> Decide.TurnPlan {
        let source = by == "click" ? "click" : "jev"
        func noted(_ made: Decide.TurnPlan, _ outcome: String) -> Decide.TurnPlan {
            var made = made
            made.planNotes.append(line + " outcome=" + outcome)
            return made
        }
        guard board.capabilities.hasAgents else {
            return noted(brainstormVoiced(session, move: "send", nil, "This host cannot start an agent. Say in one short"
                                          + " line that the design doc stays on the board.", source: source), "no-agents")
        }
        if by == "voice" {
            let gate = requested("brainstorm-send")
            guard gate.acts else {
                return noted(loopSendHeld(pack: "brainstorm", session,
                                          request: session.saidBack.isEmpty ? session.request : session.saidBack,
                                          note: gate.note) {
                    brainstormVoiced(session, move: "send", nil, $0, budget: .short)
                }, "held")
            }
        }
        switch loopSendKind(session) {
        case .whenReady:
            return noted(brainstormVoiced(session, move: "send", .sendPending, LoopVoice.sendWhenReady, source: source,
                                          budget: .oneAcknowledgingLine), "when-ready")
        case let .asksFirst(first):
            return noted(brainstormVoiced(session, move: "send", .sendPending, LoopVoice.asksFirst(first), source: source,
                                          budget: .oneAcknowledgingLine), "asks-first question=\(first.id)")
        case let .now(picks):
            return noted(brainstormVoiced(session, move: "send", .send(by: by == "click" ? "click" : "voice"),
                                          LoopVoice.sent, source: source), "send picks=\(picks.count)")
        }
    }

    /// New work is never sent while a brainstorm is live: the voice asks whether to drop the brainstorm (`dropLoopForWork`). Only an empty turn gets the keeping line.
    func brainstormOtherWork(_ session: BrainstormSession) -> Decide.TurnPlan {
        let words = heardWords.trimmingCharacters(in: .whitespacesAndNewlines)
        if words.isEmpty {
            return brainstormVoiced(session, move: "other-work", nil,
                                    "The person asked for other work while this brainstorm runs. Say in a few words"
                                    + " that you are keeping the brainstorm, and that they can drop it first by saying"
                                    + " so. Nothing is sent.", budget: .oneAcknowledgingLine)
        }
        var made = brainstormVoiced(session, move: "other-work", .otherWork(request: words),
                                    "The person asked for other work while this brainstorm runs: \"\(words)\". Ask them"
                                    + " in one short line whether to drop the brainstorm and start on this instead,"
                                    + " or keep the brainstorm. Nothing is sent.")
        made.offer = dropLoopOffer(pack: "brainstorm", request: words)
        made.planNotes.append("[canvas island-plan] brainstorm other-work offer=drop_loop_for_work:brainstorm"
                              + " pending_before=\(session.pendingRequest == nil ? "none" : "set") held=on-reply"
                              + " outcome=asked-drop-or-keep")
        return made
    }

    /// The loop's four layers (`LoopTurnReading`): L1 structural, L2 stop/wait, L3
    /// `brainstorm_move` at its floor, L4 the handler's details. nil hands the turn on.
    func brainstormTurn() -> Decide.TurnPlan? {
        // L1: structural checks only.
        guard turn.source != .click, let session = board.brainstorm, session.isLive, let answers,
              let chosen = answers.brainstormMove else { return nil }
        var reading = LoopTurnReading(pack: "brainstorm")
        // L2.
        if loopStops {
            reading.control = .stop
            reading.detail("control_kind", "stop@\(Self.p(answers.controlKind?.confidence))")
            return loopTurnNoted(nil, reading)
        }
        let floor = Decide.agentRunRecommendationFloor
        let asked = loopAsked(session)
        // L3: one owner, `brainstorm_move`.
        let move = loopMove(.brainstormMove, chosen: chosen.value.rawValue, confidence: chosen.confidence) { option, p in
            p >= (option == JevAnswers.BrainstormMove.answer.rawValue && asked != nil ? t.loopAnswer : floor)
        }
        reading.probability = move.probability
        let action = move.option.flatMap(JevAnswers.BrainstormMove.init(rawValue:))
        let wait = loopWaits(pack: "brainstorm")
        if wait.fires {
            reading.control = .wait
            reading.action = "wait"
            reading.probability = answers.saysWait
            return loopTurnNoted(brainstormWait(session, answering: action == .answer, &reading), reading)
        }
        guard let action else {
            reading.action = "ask"
            reading.detail("top", move.top ?? "none")
            reading.detail("floor", "\(floor)")
            var made = brainstormVoiced(session, move: "ask", nil, LoopVoice.unsure(asked ?? session.nextQuestion),
                                        budget: .oneAcknowledgingLine)
            made.planNotes.append(wait.note)
            return loopTurnNoted(made, reading)
        }
        reading.action = action.rawValue
        // L4: the action's handler, which reads only its own details.
        var made = brainstormHandlers[action]?(self, session, &reading)
        made?.planNotes.append(wait.note)
        return loopTurnNoted(made, reading)
    }

    typealias BrainstormHandler = (Decide.TurnRules, BrainstormSession, inout LoopTurnReading) -> Decide.TurnPlan?

    /// One `brainstorm_move` option, one handler; a handler sees only its own details.
    var brainstormHandlers: [JevAnswers.BrainstormMove: BrainstormHandler] {
        [
            .answer: { $0.brainstormAnswer($1, &$2) },
            .go: { $0.brainstormGo($1, &$2) },
            .send: { $0.brainstormSendMove($1, &$2) },
            .approve: { $0.brainstormApproveMove($1, &$2) },
            .park: { $0.brainstormPark($1, &$2) },
            .aside: { $0.brainstormAside($1, &$2) },
            .show: { $0.brainstormShow($1, &$2) },
            .checkIn: { $0.brainstormCheckIn($1, &$2) },
            .adds: { $0.brainstormAdds($1, &$2) },
            .stressTest: { $0.brainstormStressTest($1, &$2) },
            .cancel: { $0.brainstormCancel($1, &$2) },
            .other: { $0.brainstormOther($1, &$2) },
        ]
    }

    private var loopWords: String { heardWords.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func brainstormMoveVoiced(_ session: BrainstormSession, _ reading: LoopTurnReading,
                                      _ step: Decide.BrainstormStep?, _ task: String,
                                      budget: Decide.VoiceBudget = .short, base: Decide.TurnPlan? = nil) -> Decide.TurnPlan {
        brainstormVoiced(session, move: reading.action, step, task, budget: budget, base: base)
    }

    /// An answer in the same words is kept; the loop asks nothing until the person speaks or clicks again.
    func brainstormWait(_ session: BrainstormSession, answering: Bool, _ reading: inout LoopTurnReading) -> Decide.TurnPlan {
        let named = loopNamedQuestion(session)
        let target = (named.question.flatMap { $0.isOpen ? $0 : nil }) ?? loopOpen(session, session.askedID)
            ?? loopAsked(session)
        let answer = answering && session.planReady
            ? target.map { LoopAnswer(id: $0.id, words: loopWords, recommended: loopRecommended) } : nil
        reading.detail("kept", answer?.id ?? "none")
        return brainstormVoiced(session, move: "wait", .wait(answer), loopWaitTask(session, answer: answer),
                                budget: .oneAcknowledgingLine)
    }

    func loopOpen<P: LoopPack>(_ pack: P, _ id: String?) -> LoopQuestion? {
        guard let id, let question = pack.question(id), question.isOpen else { return nil }
        return question
    }

    /// `takes_recommendation` at the move floor: my pick, not the person's
    /// own words.
    var loopRecommended: Bool { (answers?.takesRecommendation ?? 0) >= Decide.agentRunRecommendationFloor }

    /// Details: `answers_question` (may name an answered question), `takes_recommendation`, `brainstorm_pick`, `also_sends` (record then send).
    func brainstormAnswer(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let words = loopWords
        guard session.planReady else {
            reading.detail("plan", "not-ready")
            return brainstormMoveVoiced(session, reading, nil, "The questions are still being prepared. Say so in one short line.",
                                        budget: .oneAcknowledgingLine)
        }
        let floor = Decide.agentRunRecommendationFloor
        let named = loopNamedQuestion(session)
        reading.detail("answers_question", named.note)
        let recommended = loopRecommended
        reading.detail("takes_recommendation", "\(Self.p(answers?.takesRecommendation))")
        let pick: String? = {
            guard let choice = answers?.brainstormPick, choice.value != JevAnswers.noneKey,
                  (jevProbability(.brainstormPick, choice) ?? 0) >= floor else { return nil }
            return choice.value
        }()
        reading.detail("pick", pick ?? "none")
        let alsoSends = (answers?.alsoSends ?? 0) >= t.loopSend
        reading.detail("also_sends", "\(Self.p(answers?.alsoSends))")
        let target = (named.question.flatMap { $0.isOpen ? $0 : nil }) ?? loopOpen(session, session.askedID)
            ?? loopAsked(session)
        func answered(_ question: BrainstormSession.Question, _ step: Decide.BrainstormStep) -> Decide.TurnPlan {
            var after = session
            after.take(step)
            reading.detail("question", question.id)
            if alsoSends, let sent = brainstormThenSend(after, first: step, &reading) { return sent }
            let taken = after.question(question.id)?.answer ?? words
            let stop = brainstormStopOffer(session, after: after, closedBy: "voice")
            if stop.deferred {
                return holdingOffer(brainstormMoveVoiced(session, reading, step,
                                                         LoopVoice.lastAnsweredRefilling(question, taken: taken, spoken: true)),
                                    stop)
            }
            return holdingOffer(brainstormMoveVoiced(session, reading, step,
                                                     LoopVoice.answered(question, taken: taken, recommended: recommended,
                                                                        then: stop.offer != nil ? Self.loopOfferTask(after)
                                                                            : after.nextTask)), stop)
        }
        // A question already answered on the card, named again.
        if let restated = named.question, !restated.isOpen, !words.isEmpty {
            reading.detail("restated", "yes")
            return answered(restated, .answer(question: restated.id, words: words, recommended: recommended))
        }
        switch session.phase {
        case .why:
            guard !words.isEmpty else { return nil }
            // A card question answered while the why was asked is recorded there.
            if let question = named.question, question.isOpen {
                return answered(question, .answer(question: question.id, words: words, recommended: recommended))
            }
            let step = Decide.BrainstormStep.answer(question: nil, words: words, recommended: false)
            reading.detail("question", "why")
            return brainstormMoveVoiced(session, reading, step, "The person said why: \"\(words)\". Keep their words."
                                        + " Confirm it in a few words. " + Self.brainstormNext(session, after: step))
        case .approaches, .draft:
            if let pick, let approach = session.approach(pick) {
                let step = Decide.BrainstormStep.pickApproach(approach.id)
                reading.detail("question", "approach")
                return withDecideForkOffer(brainstormMoveVoiced(session, reading, step, "The person picked the approach"
                                                                + " \"\(approach.title)\". Confirm it in a few words, and say"
                                                                + " that you are writing the design doc on the board now."),
                                           session)
            }
            // A question asked in the draft phase is answered like any other.
            guard session.phase == .draft, target != nil else {
                return brainstormMoveVoiced(session, reading, nil, session.nextTask)
            }
        case .approval:
            guard let target else {
                // "Sounds good" is not approval (rule 10).
                reading.detail("question", "none")
                var made = said(Decide.Line.brainstormNotApproval(typed: turn.typed))
                made.planNotes.append(brainstormEvidence(outcome: "not-approval"))
                return made
            }
            return answered(target, .answer(question: target.id, words: words, recommended: recommended))
        case .approved:
            // The voice asked whether to send it now: only a request hands it off.
            reading.detail("question", "send-now")
            return brainstormSend(session, by: "voice",
                                  line: "[canvas island-plan] loop send pack=brainstorm source=jev phase=approved")
        case .playback:
            reading.detail("question", "playback")
            let step = Decide.BrainstormStep.playbackConfirmed
            return brainstormMoveVoiced(session, reading, step, "The person said the playback is right. "
                                        + Self.brainstormNext(session, after: step))
        default:
            break
        }
        if let pick, let dot = pick.firstIndex(of: ".") {
            let id = String(pick[..<dot])
            let key = String(pick[pick.index(after: dot)...])
            if let question = loopOpen(session, id), let option = question.options.first(where: { $0.key == key }) {
                let step = Decide.BrainstormStep.pick(question: id, option: key)
                var after = session
                after.take(step)
                reading.detail("question", id)
                if alsoSends, let sent = brainstormThenSend(after, first: step, &reading) { return sent }
                let stop = brainstormStopOffer(session, after: after, closedBy: "voice")
                return holdingOffer(brainstormMoveVoiced(session, reading, step,
                                                         LoopVoice.answered(question, taken: option.title, recommended: false,
                                                                            then: stop.offer != nil ? Self.loopOfferTask(after)
                                                                                : after.nextTask)), stop)
            }
        }
        guard let target else {
            reading.detail("question", "none")
            return brainstormMoveVoiced(session, reading, nil, "No question is open now. Say so in one short line. "
                                        + session.nextTask)
        }
        return answered(target, .answer(question: target.id, words: words, recommended: recommended))
    }

    /// Two asks in one sentence: record `first`, then send from `after`. `nil` when not a request.
    private func brainstormThenSend(_ after: BrainstormSession, first: Decide.BrainstormStep,
                                    _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        guard board.capabilities.hasAgents else { return nil }
        let gate = requested("brainstorm-send")
        reading.detail("act", gate.acts ? "act" : "held")
        guard gate.acts else { return nil }
        reading.detail("then", "send")
        var made = brainstormSend(after, by: "voice",
                                  line: "[canvas island-plan] loop send pack=brainstorm source=jev also_sends="
                                      + "\(Self.p(answers?.alsoSends)) cut=\(t.loopSend)")
        made.brainstormFirst = first
        return made
    }

    func brainstormGo(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        reading.detail("open", "\(session.openQuestions.count)")
        guard session.planReady, session.isAsking else {
            return brainstormMoveVoiced(session, reading, nil, "The questions are not open on the card now. Say so in one"
                                        + " short line. " + session.nextTask, budget: .oneAcknowledgingLine)
        }
        // Go takes Bicycle's picks for every open question: only a request commits them.
        let gate = requested("brainstorm-go")
        guard gate.acts else {
            var made = brainstormMoveVoiced(session, reading, nil, LoopVoice.unsure(loopOpen(session, session.askedID)),
                                            budget: .oneAcknowledgingLine)
            made.planNotes.append(gate.note)
            return made
        }
        var after = session
        after.take(.go)
        let stop = brainstormStopOffer(session, after: after, closedBy: "go")
        return holdingOffer(brainstormMoveVoiced(session, reading, .go, LoopVoice.go(session, pressed: false)
                                                 + (stop.offer != nil ? Self.loopOfferTask(after) : after.nextTask)), stop)
    }

    /// Details: the send option at `t.loopSend` (under it nothing is sent), and `takes_recommendation`.
    func brainstormSendMove(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let send = loopSendReading(pack: "brainstorm", key: .brainstormMove,
                                   option: JevAnswers.BrainstormMove.send.rawValue, click: false)
        reading.detail("send_cut", "\(t.loopSend)")
        reading.detail("open", "\(session.openQuestions.count)")
        reading.detail("takes_recommendation", "\(Self.p(answers?.takesRecommendation))")
        guard send.sends else {
            var made = brainstormMoveVoiced(session, reading, nil, LoopVoice.sendUnsure(loopOpen(session, session.askedID)),
                                            budget: .oneAcknowledgingLine)
            made.planNotes.append(send.line + " outcome=under-cut")
            return made
        }
        return brainstormSend(session, by: "voice", line: send.line)
    }

    /// Approve the written design doc, in the approval phase only.
    func brainstormApproveMove(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        reading.detail("phase", session.phase.rawValue)
        // Approval is not walked before a send; a sure approval before the draft writes the doc and
        // sends.
        if session.planReady, [.why, .frontier, .playback, .approaches].contains(session.phase),
           (answers?.probabilities[JevAnswers.Key.brainstormMove.rawValue]?[JevAnswers.BrainstormMove.approve.rawValue]
               ?? answers?.brainstormMove?.confidence ?? 0) >= t.brainstormApprove {
            reading.detail("approve_cut", "\(t.brainstormApprove)")
            return brainstormSend(session, by: "voice",
                                  line: "[canvas island-plan] brainstorm approve before draft phase=\(session.phase.rawValue)")
        }
        guard session.phase == .approval else {
            let early = [.look, .why, .frontier, .playback, .approaches].contains(session.phase)
            return brainstormMoveVoiced(session, reading, nil, early ? "The design doc is not written yet, so there is nothing"
                                        + " to approve. Say so in one short line. " + session.nextTask : session.nextTask)
        }
        let approve = answers?.probabilities[JevAnswers.Key.brainstormMove.rawValue]?[JevAnswers.BrainstormMove.approve.rawValue]
            ?? answers?.brainstormMove?.confidence ?? 0
        reading.detail("approve_cut", "\(t.brainstormApprove)")
        let gate = requested("brainstorm-approve")
        guard approve >= t.brainstormApprove, gate.acts else {
            var made = said(Decide.Line.brainstormNotApproval(typed: turn.typed))
            made.planNotes += [brainstormEvidence(outcome: "not-approval"), gate.note]
            return made
        }
        return brainstormMoveVoiced(session, reading, brainstormApproveStep(by: "voice"), brainstormApprovedTask)
    }

    func brainstormPark(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let named = loopNamedQuestion(session)
        reading.detail("answers_question", named.note)
        guard let target = (named.question.flatMap { $0.isOpen ? $0 : nil }) ?? loopOpen(session, session.askedID)
        else { return nil }
        reading.detail("question", target.id)
        let step = Decide.BrainstormStep.park(question: target.id)
        var after = session
        after.take(step)
        let stop = brainstormStopOffer(session, after: after, closedBy: "park")
        return holdingOffer(brainstormMoveVoiced(session, reading, step,
                                                 LoopVoice.parked(target, then: stop.offer != nil ? Self.loopOfferTask(after)
                                                                      : after.nextTask)), stop)
    }

    func brainstormAside(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let words = loopWords
        guard !words.isEmpty else { return nil }
        return brainstormMoveVoiced(session, reading, .parkIdea(words),
                                    LoopVoice.parkedIdea(words, current: loopOpen(session, session.askedID)))
    }

    /// Show: drawn, never parked. Details: `named_place`, then
    /// `named_format`, then `purpose` (`loopShowWhere`).
    func brainstormShow(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let words = loopWords
        guard !words.isEmpty else { return nil }
        let shown = loopShow(session, islandID: session.islandID,
                             intent: session.saidBack.isEmpty ? session.request : session.saidBack, words: words, &reading)
        return brainstormMoveVoiced(session, reading, nil, shown.voiceTask ?? "", base: shown)
    }

    /// "Do you understand?": one line, then the question asked last. After
    /// a wait it picks the loop up.
    func brainstormCheckIn(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        if session.waiting { return brainstormResumeAfterWait(session, &reading) }
        return brainstormMoveVoiced(session, reading, nil, loopCheckInTask(session))
    }

    private func brainstormResumeAfterWait(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan {
        reading.detail("waiting", "resume")
        return brainstormMoveVoiced(session, reading, .resume, "The person is back after asking to wait. "
                                    + Self.brainstormNext(session, after: .resume))
    }

    func brainstormAdds(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let words = loopWords
        guard !words.isEmpty else { return nil }
        let target = loopOpen(session, session.askedID) ?? loopAsked(session)
        let again = target.map { " Then ask the open question again, briefly: \($0.ask) Recommended: \($0.recommended)" } ?? ""
        return brainstormMoveVoiced(session, reading, .note(words), "The person added: \"\(words)\". Confirm in a few words"
                                    + " that it goes into the design doc as their words." + again)
    }

    func brainstormStressTest(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        let step = Decide.BrainstormStep.stressTest
        return brainstormMoveVoiced(session, reading, step, "The person asked you to question harder. Ask every open"
                                    + " question that changes the build, one at a time. "
                                    + Self.brainstormNext(session, after: step))
    }

    func brainstormCancel(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        if let pending = session.pendingRequest, let pack = agentRunPack {
            reading.detail("for", "pending-work")
            return brainstormMoveVoiced(session, reading, .replace(request: pending), "The person dropped the brainstorm for"
                                        + " the new work: \"\(pending)\". Say in a few words that the brainstorm is"
                                        + " dropped. " + Self.agentRunOpenTask(pack))
        }
        return brainstormMoveVoiced(session, reading, .cancel, "The person dropped the brainstorm. Say in a few words that"
                                    + " nothing was built.", budget: .oneAcknowledgingLine)
    }

    /// New agent work is never sent while the brainstorm runs; anything else goes to the usual rules.
    func brainstormOther(_ session: BrainstormSession, _ reading: inout LoopTurnReading) -> Decide.TurnPlan? {
        if session.waiting { return brainstormResumeAfterWait(session, &reading) }
        guard let pick = skillPick, let pack = agentRunPack, PresentationSkill.normalisedID(pack.id) == pick else {
            reading.detail("skill", skillPick ?? "none")
            return nil
        }
        reading.detail("changes_project", "\(Self.p(answers?.changesProject))")
        if let changes = answers?.changesProject, changes < t.changesProjectCut { return nil }
        return brainstormOtherWork(session)
    }
}
