import Foundation
import Base
import VoiceTurn

// L1 (is this turn for me) and L2 (stop, wait, act, replies to a held offer) are fixed layers
// before `which_action` (L3).

extension Decide.TurnRules {

    // MARK: Reading the answers the fixed layers own

    /// One choice question, so the shares add. Noise is never read on a typed turn.
    func turnKindShare(_ kinds: [JevAnswers.TurnKind]) -> Double {
        let top = answers?.turnKind.map { (value: $0.value.rawValue, confidence: $0.confidence) }
        return kinds.reduce(0) { sum, kind in
            if kind == .noise, turn.typed { return sum }
            return sum + (probability(.turnKind, kind.rawValue, top: top) ?? 0)
        }
    }

    /// Jev reads the turn as a reply to the held offer.
    var repliesToOffer: Bool { turnKindShare([.answerToOffer]) >= t.choiceConfidenceFloor }

    /// A reply to the held offer that says yes.
    var acceptsOffer: Bool { repliesToOffer && (answers?.acceptsPendingOffer ?? 0) >= t.acceptsPendingOffer }

    func controlShare(_ kind: JevAnswers.ControlKind) -> Double {
        let top = answers?.controlKind.map { (value: $0.value.rawValue, confidence: $0.confidence) }
        return probability(.controlKind, kind.rawValue, top: top) ?? 0
    }

    func whichActionShare(_ keys: Set<String>) -> Double {
        guard let shares = whichActionProbabilities else { return 0 }
        return shares.reduce(0) { sum, entry in
            keys.contains(Decide.ActionCatalogue.normalised(entry.key)) ? sum + entry.value : sum
        }
    }

    /// The person is only acknowledging: `which_action` acknowledge at the choice floor.
    var onlyAcknowledges: Bool {
        whichActionShare(["acknowledge"]) >= t.choiceConfidenceFloor
    }

    /// The turn asks for work: the work level's share at its one bar.
    var asksForWorkNow: Bool {
        (actionRanking.workShare ?? 0) >= Decide.workBar(t)
    }

    func fixedLine(_ layer: String, _ action: String, _ reads: String) -> String {
        fixedLayerLine(layer, action, reads: reads)
    }

    static func f(_ value: Double) -> String { String(format: "%.2f", value) }

    // MARK: L0: has the person finished

    /// The one reading of `request_finished`: the person has more to say.
    var requestUnfinished: Bool {
        (answers?.requestFinished).map { $0 < t.briefReview.finishedCut } ?? false
    }

    /// A spoken turn the person has not finished waits silently for more words, which join it; after
    /// `waitSeconds` of silence the plan answers what was said. Noise has nothing to hold; dictation is written
    /// as it comes; a control (stop, pause, resume…) at the choice floor acts at once.
    func heldForRest(_ made: Decide.TurnPlan) -> Decide.TurnPlan {
        guard turn.source == .speech, let finished = answers?.requestFinished else { return made }
        switch made.intent {
        case .noise, .edit(_, .dictate): return made
        default: break
        }
        let policy = t.briefReview
        let control = JevAnswers.ControlKind.allCases.filter { $0 != JevAnswers.ControlKind.none }
            .map { (kind: $0, share: controlShare($0)) }.max { $0.share < $1.share }
        let controls = (control?.share ?? 0) >= t.choiceConfidenceFloor
        var held = made
        held.waitsForRest = !controls && requestUnfinished
        held.planNotes.append(fixedLine("L0", held.waitsForRest ? "hold_for_rest" : controls ? "control_acts" : "finished",
                                        "request_finished=\(Self.f(finished)) cut=\(policy.finishedCut)"
                                            + " control_kind=\(control.map { "\($0.kind.rawValue)@\(Self.f($0.share))" } ?? "none")"
                                            + " floor=\(t.choiceConfidenceFloor) wait=\(policy.waitSeconds)s"))
        return held
    }

    // MARK: L1: is this turn for me

    func fixedL1(_ answers: JevAnswers) -> Decide.TurnPlan? {
        if let intelligible = answers.requestIntelligible, intelligible < t.requestIntelligible {
            let reads = "request_intelligible=\(Self.f(intelligible)) cut=\(t.requestIntelligible)"
                + " guess_floor=\(Decide.guessMeaningFloor)"
            // A request about the skill subject in play gets the skill's explanation, not a check question.
            if intelligible >= Decide.guessMeaningFloor,
               let made = skillRequestInGuessBand(intelligible: intelligible) {
                return noted(made, fixedLine("L1", "skill_in_guess_band", reads))
            }
            if intelligible >= Decide.guessMeaningFloor { return noted(guessMeaning(), fixedLine("L1", "guess_meaning", reads)) }
            return noted(said(Decide.Line.unintelligible(turn.text, typed: turn.typed)), fixedLine("L1", "unintelligible", reads))
        }
        let noise = turnKindShare([.noise])
        if noise >= t.choiceConfidenceFloor {
            return noted(plan(.noise, pieces: [], budget: .none),
                         fixedLine("L1", "noise", "turn_kind_noise=\(Self.f(noise)) cut=\(t.choiceConfidenceFloor)"))
        }
        if let made = askWhichReading() {
            let score = answers.oneReading.map { Self.f($0.score) } ?? "unanswered"
            return noted(made, fixedLine("L1", "ask_which_reading", "one_reading=\(score) cut=\(t.oneReadingAskBelow)"))
        }
        return nil
    }

    // MARK: L2: stop, wait, act, and the replies to a held offer

    func fixedL2(_ answers: JevAnswers) -> Decide.TurnPlan? {
        let accepts = answers.acceptsPendingOffer
        let offerReads = "accepts_pending_offer=\(accepts.map(Self.f) ?? "unanswered") cut=\(t.acceptsPendingOffer)"
        // A yes presses Send on the dispatch sheet waiting on this board.
        if let offer = board.pendingOffer, case .consent = offer.kind, acceptsOffer, let made = accept(offer) {
            return noted(made, fixedLine("L2", "accept_consent", offerReads))
        }
        if let made = stopLayer() { return made }
        // The reply to "Which agent should I stop?": the task Jev names.
        if case .stopTask(task: nil) = board.pendingOffer?.kind, let task = namedOpenTask {
            return noted(stopped(task.id), fixedLine("L2", "stop_named_task", "open_task=\(task.id)"))
        }
        // The replies to a held loop offer log their own L2 line.
        if let made = loopOfferReply() { return made }
        if let made = heldOfferReply(answers, reads: offerReads) { return made }
        if let made = rankedCodeMapFirst() { return made }
        if let made = confirmLayer() { return made }
        return actLayer()
    }

    /// A named or pointed-at task stops at the act cut; otherwise Canvas asks which. A sure stop with no task stops the speech or walk.
    /// In the ask band, stop words that `task_action` reads more as refine are words for the task, not a stop.
    func stopLayer() -> Decide.TurnPlan? {
        let stopShare = controlShare(.stop)
        let sure = stopShare >= t.controlStopCut
        let mass = board.openTasks.isEmpty ? 0 : (stopMass ?? 0)
        let refine = answers?.taskAction.flatMap { action in
            probability(.taskAction, JevAnswers.TaskAction.refine.rawValue,
                        top: (value: action.value.rawValue, confidence: action.confidence))
        } ?? 0
        let asks = mass >= t.stopsRunningTaskAsk && (mass >= t.stopsRunningTask || mass > refine)
        guard sure || asks else { return nil }
        let reads = "control_kind_stop=\(Self.f(stopShare)) cut=\(t.controlStopCut) task_stop_mass=\(Self.f(mass))"
            + " task_action_refine=\(Self.f(refine)) ask_cut=\(t.stopsRunningTaskAsk) act_cut=\(t.stopsRunningTask)"
        if let task = stoppedTask() {
            if sure { return noted(stopped(task), fixedLine("L2", "stop_task", reads)) }
            let action: JevAnswers.TaskAction = answers?.taskAction?.value == .cancel ? .cancel : .stop
            let ref = Decide.TaskRef(task: task, action: action)
            return noted(plan(.work(ref), pieces: [], budget: .none, actions: [.send(ref)]),
                         fixedLine("L2", "\(action.rawValue)_task", reads))
        }
        if let asked = askToStop() { return noted(asked, fixedLine("L2", "ask_stop", reads)) }
        guard sure else { return nil }
        return noted(control(.stop), fixedLine("L2", "stop_speaking", reads))
    }

    /// Only a turn Jev reads as a reply to the held offer answers it: a yes, a named option or a no. Between the cuts the offer stays held.
    func heldOfferReply(_ answers: JevAnswers, reads: String) -> Decide.TurnPlan? {
        guard let offer = board.pendingOffer, repliesToOffer else { return nil }
        let reply = turnKindShare([.answerToOffer])
        // Words that answer "What should the agent do?" go out beside the held request, as separate words.
        if case let .askTask(held) = offer.kind, (answers.acceptsPendingOffer ?? 1) > t.declinesPendingOffer {
            return noted(answering(.accept, dispatch(brief: held)),
                         fixedLine("L2", "answer_ask_task", reads + " turn_kind_answer_to_offer=\(Self.f(reply))"))
        }
        if acceptsOffer, !offerIsAboutOtherIsland(offer), let made = accept(offer) {
            return noted(made, fixedLine("L2", "accept_offer", reads))
        }
        let replyReads = reads + " turn_kind_answer_to_offer=\(Self.f(reply)) declines_cut=\(t.declinesPendingOffer)"
        // "Context or Done when?": the named option takes the held words.
        if case let .choosePart(surface, options, words, mode) = offer.kind,
           let key = choice(answers.offerChoice), let option = options.first(where: { $0.key == key }) {
            let made = answering(.accept, editPlan(Address(surface: surface, part: option.key), mode: mode,
                                                   words: words, section: Self.section(option.label)))
            return noted(made, fixedLine("L2", "choose_part", replyReads))
        }
        if case let .waysDeeper(island, options, pr) = offer.kind, !namesOtherIsland(than: island),
           let key = choice(answers.offerChoice), options.contains(where: { $0.key == key }),
           let made = wayDeeper(key, pr: pr) {
            return noted(answering(.accept, made), fixedLine("L2", "way_deeper", replyReads))
        }
        guard let accepts = answers.acceptsPendingOffer, accepts <= t.declinesPendingOffer else { return nil }
        if let made = rankedOverHeldOffer(fixedLine("L2", "decline_and_act", replyReads)) { return made }
        return noted(declinePlan(offer), fixedLine("L2", "decline_offer", replyReads))
    }

    /// A no to the held offer. A press and a reply in words both land here.
    func declinePlan(_ offer: Decide.Offer) -> Decide.TurnPlan {
        if case .sendAgent = offer.kind {
            return answering(.decline, said(Decide.Line.offerDeclined, intent: .offerReply(.decline)))
        }
        if let combined = declineCombined(offer) { return answering(.decline, combined) }
        if offer.isVoiceQuestion { return answering(.decline, declined()) }
        return answering(.decline, plan(.offerReply(.decline), pieces: [voice()], budget: .short))
    }

    /// A confirm of a task: `task_action` confirm at its cut, on a task Jev
    /// named or the person pointed at.
    func confirmLayer() -> Decide.TurnPlan? {
        guard let action = answers?.taskAction else { return nil }
        let top = (value: action.value.rawValue, confidence: action.confidence)
        let confirm = probability(.taskAction, JevAnswers.TaskAction.confirm.rawValue, top: top) ?? 0
        guard confirm >= t.taskActionCut(.confirm), let task = namedOpenTask?.id ?? pointedTask else { return nil }
        let ref = Decide.TaskRef(task: task, action: .confirm)
        return noted(plan(.work(ref), pieces: [], budget: .none, actions: [.send(ref)]),
                     fixedLine("L2", "confirm_task", "task_action_confirm=\(Self.f(confirm)) cut=\(t.taskActionCut(.confirm))"))
    }

    /// Resize and island controls act at their sure cuts whatever kind Jev gave the turn.
    func actLayer() -> Decide.TurnPlan? {
        for kind in [JevAnswers.ControlKind.maximize, .restore] where controlShare(kind) >= t.controlResizeCut {
            return noted(resize(kind), fixedLine("L2", "resize", "control_kind_\(kind.rawValue)="
                                                 + "\(Self.f(controlShare(kind))) cut=\(t.controlResizeCut)"))
        }
        for kind in [JevAnswers.ControlKind.startServer, .stopServer, .pressButton, .present, .exitPresent]
        where controlShare(kind) >= t.controlServeCut {
            guard let made = islandControl(kind) else { continue }
            return noted(made, fixedLine("L2", "island_control", "control_kind_\(kind.rawValue)="
                                         + "\(Self.f(controlShare(kind))) cut=\(t.controlServeCut)"))
        }
        // Needs `turn_kind` control too: `control_kind` alone once scored undo 0.63 on an edit turn.
        let floor = t.choiceConfidenceFloor
        let controlTurn = turnKindShare([.control])
        guard controlTurn >= floor else { return nil }
        if controlShare(.pause) >= floor {
            return noted(control(.pause), fixedLine("L2", "pause", "turn_kind_control=\(Self.f(controlTurn)) control_kind_pause=\(Self.f(controlShare(.pause))) cut=\(floor)"))
        }
        // Undo and done writing need a document being written; otherwise L3 decides.
        if controlShare(.undo) >= floor, board.editTarget != nil {
            return noted(control(.undo), fixedLine("L2", "undo", "turn_kind_control=\(Self.f(controlTurn)) control_kind_undo=\(Self.f(controlShare(.undo))) cut=\(floor)"))
        }
        if controlShare(.doneWriting) >= floor, openNotepad == nil, board.writingFocus != nil || board.editTarget != nil {
            return noted(control(.doneWriting), fixedLine("L2", "done_writing",
                                                         "turn_kind_control=\(Self.f(controlTurn)) control_kind_done_writing=\(Self.f(controlShare(.doneWriting))) cut=\(floor)"))
        }
        for kind in [JevAnswers.ControlKind.next, .back, .goto, .startOver, .resume] where controlShare(kind) >= floor {
            let reads = "turn_kind_control=\(Self.f(controlTurn)) control_kind_\(kind.rawValue)="
                + "\(Self.f(controlShare(kind))) cut=\(floor)"
            if let made = walkThrough(.control) { return noted(made, fixedLine("L2", "walk", reads)) }
            guard controlledWalk != nil || deckIsland != nil else { return nil }
            return noted(control(kind), fixedLine("L2", "walk_step", reads))
        }
        return nil
    }
}
