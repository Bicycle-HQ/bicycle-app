import Foundation
import Base
import VoiceTurn

// Rules every question-loop pack shares. `loopPlan` marks the turn as the loop's own, so the reply follows only `LoopVoice`.

extension Decide.TurnRules {

    /// What a press on a card's field means for `pack`.
    enum LoopCardPress {
        /// The field is not open on the card now.
        case closed
        /// The typed box was empty.
        case emptyBox
        /// `channel`: `.form` for an option click, `.typed` for typed text.
        case answer(LoopQuestion, words: String, recommended: Bool, channel: QuestionLoop.Channel)
    }

    /// A voice-only plan of a loop turn: the loop owns the reply.
    func loopPlan(budget: Decide.VoiceBudget) -> Decide.TurnPlan {
        var made = plan(.answer, pieces: [voice()], budget: budget)
        made.loopSpeaks = true
        return made
    }

    /// The step is applied and nothing is said.
    func silentLoopStep(_ pack: String, _ step: String, phase: String,
                        _ set: (inout Decide.TurnPlan) -> Void) -> Decide.TurnPlan {
        var made = plan(.answer, pieces: [], budget: .none)
        set(&made)
        made.planNotes.append("[canvas island-plan] \(pack) move=click step=\(step) phase=\(phase) self_fill=yes"
                              + " spoken=none")
        return made
    }

    // MARK: Only a request starts an action

    /// What the person does this turn; the one reading, kept on the turn record as `act`.
    var personAct: JevAnswers.PersonAct? { answers?.act(cut: t.personActCut) }

    /// J6: every option's probability, the cut and what was read.
    var personActLine: String {
        let shares = answers?.probabilities[JevAnswers.Key.personAct.rawValue] ?? [:]
        let shown = shares.isEmpty ? "unanswered" : JevAnswers.PersonAct.allCases
            .map { "\($0.rawValue):" + String(format: "%.2f", shares[$0.rawValue] ?? 0) }.joined(separator: ",")
        return "[canvas person-act] \(shown) cut=\(t.personActCut) read=\(personAct?.rawValue ?? "unanswered")"
    }

    /// Whether this turn may run `step`. Only a request acts; readiness never does.
    func requested(_ step: String) -> (acts: Bool, note: String) {
        let acts = personAct == .act
        return (acts, personActLine + " step=\(step) outcome=" + (acts ? "act" : "held"))
    }

    /// A send the person did not ask for: nothing is sent and the send is offered, so a yes sends.
    func loopSendHeld<P: LoopPack>(pack: String, _ loop: P, request: String, note: String,
                                   voiced: (String) -> Decide.TurnPlan) -> Decide.TurnPlan {
        let open = loop.openQuestions.count
        var made = voiced(LoopVoice.sendHeld)
        made.offer = Decide.Offer(asked: open == 0 ? "Send it now?" : "Send anyway?",
                                  kind: .sendLoopBrief(pack: pack, request: request))
        made.held = TurnRecord.Outcome(part: pack, state: "not-sent",
                                       reason: open == 0 ? "every question is answered" : "\(open) question(s) still open")
        made.planNotes.append(note)
        return made
    }

    // MARK: The last answer

    /// The held send offer when the last open question closes or Jev says enough. Presses stay
    /// silent while a question is open; `questionCap` stops regardless. One owner of when questions
    /// stop.
    func loopSendOffer<P: LoopPack>(pack: String, before: P, after: P, closedBy: String,
                                    request: String) -> LoopStop {
        let enough = loopEnoughReading(pack: pack, after: after)
        func kept(_ outcome: String, _ reason: String) -> LoopStop {
            LoopStop(offer: nil, notes: [enough.line(outcome: outcome, reason: reason)])
        }
        guard before.planReady, !after.waiting, !after.sendPending else { return kept("not-asked", "loop-holds") }
        if case .sendLoopBrief? = board.pendingOffer?.kind { return kept("not-asked", "offer-held") }
        let offer = Decide.Offer(asked: "Send the brief to a background agent now?",
                                 kind: .sendLoopBrief(pack: pack, request: request))
        func offered(_ outcome: String, _ reason: String) -> LoopStop {
            let closed = before.openQuestions.first { after.question($0.id)?.isOpen != true }?.id ?? "none"
            return LoopStop(offer: offer, notes: [
                enough.line(outcome: outcome, reason: reason),
                "[canvas island-plan] loop last-answer pack=\(pack) closed_by=\(closedBy) question=\(closed)"
                    + " stop=\(reason) offer=\(offer.kind.traceName) held=on-reply outcome=asked-to-send",
            ], reason: reason)
        }
        // No question left: the last open one closed, the planner asks no more, or the cap.
        if before.nextQuestion != nil, after.nextQuestion == nil {
            return after.capReached ? offered("hard-cap", "cap") : offered("offer-send", "no-question-left")
        }
        guard after.nextQuestion != nil else { return kept("not-asked", "not-asking") }
        guard after.answeredCount >= after.enoughAfter else { return kept("not-asked", "under-n") }
        guard let p = enough.pEnough else { return kept("ask-more", "unanswered") }
        guard p > t.loopEnoughCut else { return kept("ask-more", "at-or-under-cut") }
        return offered("offer-send", "over-cut")
    }

    /// What `loopSendOffer` decided: the held send offer when the questions
    /// stop, and the trace lines written on every read.
    struct LoopStop {
        var offer: Decide.Offer?
        var notes: [String]
        /// Why the questions stopped, when they did: `no-question-left`,
        /// `over-cut` or `cap`.
        var reason: String? = nil
        /// The offer waits for the brainstorm's refill.
        var deferred = false
    }

    /// The plan with the step's loop notes, and the send offer held when
    /// the questions stopped.
    func holdingOffer(_ made: Decide.TurnPlan, _ stop: LoopStop) -> Decide.TurnPlan {
        var made = made
        if let offer = stop.offer { made.offer = offer }
        made.planNotes += stop.notes
        return made
    }

    /// Level probabilities, not the mean (J2).
    struct LoopEnoughReading {
        let pack: String
        let answered: Int
        let after: Int
        let cap: Int
        let levels: [String: Double]
        let cut: Double
        /// P(level 2) + P(level 3); `nil` when Jev gave no probabilities.
        var pEnough: Double? {
            levels.isEmpty ? nil : (levels["2"] ?? 0) + (levels["3"] ?? 0)
        }

        func line(outcome: String, reason: String) -> String {
            let shown = levels.isEmpty ? "unanswered"
                : ["0", "1", "2", "3"].map { "\($0):" + String(format: "%.2f", levels[$0] ?? 0) }.joined(separator: ",")
            return "[canvas loop-enough] pack=\(pack) answered=\(answered) n=\(after) cap=\(cap) levels=\(shown)"
                + " p_enough=\(Decide.TurnRules.p(pEnough)) cut=\(cut) outcome=\(outcome) reason=\(reason)"
        }
    }

    func loopEnoughReading<P: LoopPack>(pack: String, after: P) -> LoopEnoughReading {
        LoopEnoughReading(pack: pack, answered: after.answeredCount, after: after.enoughAfter, cap: after.questionCap,
                          levels: answers?.probabilities[JevAnswers.Key.enoughToStart.rawValue] ?? [:],
                          cut: t.loopEnoughCut)
    }

    /// The same step as the card's Send the brief; from a brainstorm a yes is `brainstormSend`.
    func loopSendOfferAccepted(_ pack: String) -> Decide.TurnPlan? {
        let line = "[canvas island-plan] loop send pack=\(pack) source=offer"
            + " accepts_pending_offer=\(Self.p(answers?.acceptsPendingOffer)) cut=\(t.acceptsPendingOffer)"
        if pack == "brainstorm", let session = board.brainstorm, session.isPreparing {
            return brainstormSend(session, by: "offer", line: line)
        }
        guard pack == "agent-run", let run = board.agentRun, run.isPreparing else {
            Trace.line(line + " outcome=no-loop")
            return nil
        }
        return agentRunSend(run, said: "", move: "offer-yes", line: line)
    }

    /// Nothing is sent and the loop goes on; with a question left under the cap, the voice asks it.
    func loopSendOfferDeclined(_ pack: String) -> Decide.TurnPlan {
        var made = loopPlan(budget: .oneAcknowledgingLine)
        made.intent = .offerReply(.decline)
        let next: LoopQuestion? = pack == "brainstorm" ? board.brainstorm?.nextQuestion : board.agentRun?.nextQuestion
        made.voiceTask = LoopVoice.sendDeclined(then: next)
        if next != nil {
            made.voiceBudget = .short
            // Self-fill ends with this step so the voice asks the next question rather than saying "take your time".
            let selfFill = pack == "brainstorm" ? board.brainstorm?.selfFill == true : board.agentRun?.selfFill == true
            if selfFill {
                if pack == "brainstorm" { made.brainstorm = .askNext } else { made.agentRun = .askNext }
            }
        }
        made.planNotes.append("[canvas island-plan] loop send pack=\(pack) source=offer"
                              + " accepts_pending_offer=\(Self.p(answers?.acceptsPendingOffer))"
                              + " decline_cut=\(t.declinesPendingOffer) outcome=declined card=kept"
                              + " next=\(next.map { "ask:" + $0.id } ?? "wait")"
                              + " self_fill_ended=\(made.brainstorm == .askNext || made.agentRun == .askNext)")
        return made
    }

    /// Every question answered, or stopped early by Jev's enough or the cap.
    static func loopOfferTask<P: LoopPack>(_ after: P) -> String {
        after.openQuestions.isEmpty ? LoopVoice.askToSend : LoopVoice.enoughToSend
    }

    // MARK: Other work while a loop is live

    /// Held as `OfferKind.dropLoopForWork`, so the reply goes through L2 and is not read as a loop turn.
    func dropLoopOffer(pack: String, request: String) -> Decide.Offer {
        let loop = pack == "brainstorm" ? "the brainstorm" : "the current agent run"
        return Decide.Offer(asked: "Drop \(loop) and start on this instead, or keep it?",
                            kind: .dropLoopForWork(pack: pack, request: request))
    }

    /// A yes drops the loop and opens the held request in its own run; a no keeps the loop and forgets the request. Anything else: `nil`.
    func dropLoopOfferReply() -> Decide.TurnPlan? {
        guard turn.source != .click, case let .dropLoopForWork(pack, request)? = board.pendingOffer?.kind,
              let answers else { return nil }
        let accepts = answers.acceptsPendingOffer
        let reply = turnKindShare([.answerToOffer])
        let line = "[canvas rank] layer=L2 group=loops offer=drop_loop_for_work:\(pack)"
            + " accepts_pending_offer=\(Self.p(accepts)) cut=\(t.acceptsPendingOffer)"
            + " turn_kind_answer_to_offer=\(Self.p(reply)) reply_cut=\(t.choiceConfidenceFloor)"
            + " decline_cut=\(t.declinesPendingOffer)"
        let yes = acceptsOffer
        let no = !yes && repliesToOffer && (accepts.map { $0 <= t.declinesPendingOffer } ?? false)
        guard yes || no else { return nil }
        return dropLoopReply(pack: pack, request: request, yes: yes, line: line)
    }

    /// Yes drops the loop for `request`; no keeps it. A press and a reply in words both land here.
    func dropLoopReply(pack: String, request: String, yes: Bool, line: String) -> Decide.TurnPlan? {
        let made: Decide.TurnPlan?
        switch (pack, yes) {
        case ("brainstorm", true):
            made = board.brainstorm.flatMap { session in
                agentRunPack.map { pack in
                    brainstormVoiced(session, move: "drop-for-work", .replace(request: request),
                                     "The person dropped the brainstorm for the new work: \"\(request)\". Say in a few"
                                     + " words that the brainstorm is dropped. " + Self.agentRunOpenTask(pack))
                }
            }
        case ("brainstorm", false):
            made = board.brainstorm.map { session in
                brainstormVoiced(session, move: "keep", .keep, "The person kept the brainstorm over the other work they"
                                 + " asked for. Say in a few words that the brainstorm goes on. "
                                 + Self.brainstormNext(session, after: .keep), budget: .oneAcknowledgingLine)
            }
        case (_, true):
            made = board.agentRun.flatMap { run in
                agentRunPack.map { pack in
                    agentRunVoiced(run, move: "drop-for-work", .replace(request: request),
                                   "The person dropped the current agent run, with nothing sent, for the new work:"
                                   + " \"\(request)\". Say in a few words that the current run is dropped. "
                                   + Self.agentRunOpenTask(pack))
                }
            }
        default:
            made = board.agentRun.map { run in
                agentRunVoiced(run, move: "keep", .keep, "The person kept the current agent run over the other work"
                               + " they asked for. Say in a few words that the run goes on. "
                               + Self.agentRunNextTask(run), budget: .oneAcknowledgingLine)
            }
        }
        guard var made else {
            Trace.line(line + " outcome=no-loop")
            return nil
        }
        made.intent = .offerReply(yes ? .accept : .decline)
        made.answersOffer = yes ? .accept : .decline
        made.planNotes.append(line + " outcome=" + (yes ? "drop-and-start" : "keep"))
        return made
    }

    /// The answer a press on field `id` gives, the same for every pack.
    func loopCardPress<P: LoopPack>(_ pack: P, id: String, value: String) -> LoopCardPress {
        guard pack.planReady, pack.isAsking || pack.nextQuestion?.id == id,
              let question = pack.askable.first(where: { $0.id == id }) else { return .closed }
        let words = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return .emptyBox }
        // Words naming one of the card's options are a click; others were typed.
        let clicked = LoopCard.options(question).contains { QuestionLoop.fold($0) == QuestionLoop.fold(words) }
        return .answer(question, words: words,
                       recommended: QuestionLoop.fold(words) == QuestionLoop.fold(question.suggested),
                       channel: clicked ? .form : .typed)
    }

    /// A spoken answer is confirmed in a few words, then `then`. `nil` while the person fills the card.
    func loopCardAnswerTask<P: LoopPack>(_ pack: P, after: P, _ question: LoopQuestion,
                                         channel: QuestionLoop.Channel, recommended: Bool,
                                         then: String) -> (task: String, budget: Decide.VoiceBudget)? {
        // Card clicks and typed answers get no voice reply; only spoken answers do.
        guard !pack.selfFill, channel == .voice else { return nil }
        let taken = after.question(question.id)?.answer ?? question.recommended
        return (LoopVoice.answered(question, taken: taken, recommended: recommended, then: then), .short)
    }

    // MARK: The loop turn, layer by layer

    /// Layer 2 of a loop turn.
    enum LoopControl: String {
        case stop, wait, act
    }

    /// One Jev question per layer: L1 structural, L2 stop/wait/act, L3 the pack's move question, L4
    /// the handler's details.
    struct LoopTurnReading {
        let pack: String
        var l1 = "live"
        var control: LoopControl = .act
        var action = "none"
        var probability: Double?
        var details: [String] = []

        mutating func detail(_ key: String, _ value: String) { details.append("\(key)=\(value)") }

        var line: String {
            "[canvas island-plan] loop turn pack=\(pack) l1=\(l1) l2=\(control.rawValue)"
                + " action=\(action)(\(Decide.TurnRules.p(probability)))"
                + " details=" + (details.isEmpty ? "none" : details.joined(separator: " "))
        }
    }

    /// A `nil` plan hands the turn to the usual rules.
    func loopTurnNoted(_ made: Decide.TurnPlan?, _ reading: LoopTurnReading) -> Decide.TurnPlan? {
        guard var made else {
            Trace.line(reading.line + " outcome=usual-rules")
            return nil
        }
        made.planNotes.append(reading.line)
        return made
    }

    /// A sure stop while an agent runs is about that agent, not the loop.
    var loopStops: Bool {
        guard let stop = answers?.controlKind, stop.value == .stop else { return false }
        return stop.confidence >= t.controlStopCut && !board.openTasks.isEmpty
    }

    /// The question asked last when open, else the next. `nil` when the loop is not at its questions.
    func loopAsked<P: LoopPack>(_ pack: P) -> LoopQuestion? {
        guard pack.planReady, pack.isAsking, !pack.selfFill else { return nil }
        if let id = pack.askedID, let question = pack.question(id), question.isOpen { return question }
        return pack.nextQuestion
    }

    /// Probabilities come from Jev's kept probabilities (J2), else the chosen option's confidence.
    func loopMove(_ key: JevAnswers.Key, chosen: String?, confidence: Double?,
                  clears: (String, Double) -> Bool) -> (option: String?, top: String?, probability: Double?) {
        let options = answers?.probabilities[key.rawValue] ?? [:]
        let top: (String, Double)? = options.isEmpty
            ? chosen.map { ($0, confidence ?? 0) }
            : options.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }.map { ($0.key, $0.value) }
        guard let top else { return (nil, nil, nil) }
        return (clears(top.0, top.1) ? top.0 : nil, top.0, top.1)
    }

    /// `answers_question` at `t.loopAnswer` (a wrong pick is said back and shown on the card). Read by the move and the
    /// answer and wait handlers.
    func loopNamedQuestion<P: LoopPack>(_ pack: P) -> (question: LoopQuestion?, note: String) {
        guard let choice = answers?.answersQuestion else { return (nil, "none") }
        let probability = answers?.probabilities[JevAnswers.Key.answersQuestion.rawValue]?[choice.value]
            ?? choice.confidence
        let note = "\(choice.value)@\(Self.p(probability))"
        guard probability >= t.loopAnswer, let question = pack.question(choice.value), !question.parked else {
            return (nil, note)
        }
        return (question, note)
    }

    /// A named place wins, then a named format, then `purpose`; each at the move floor.
    enum LoopShowWhere: String {
        case whiteboard, card, find
    }

    func loopShowWhere() -> (where: LoopShowWhere, details: [String]) {
        let cut = Decide.agentRunRecommendationFloor
        func p(_ key: JevAnswers.Key, _ option: String) -> Double {
            answers?.probabilities[key.rawValue]?[option] ?? 0
        }
        let whiteboard = p(.namedPlace, JevAnswers.NamedPlace.whiteboard.rawValue)
        let island = namedIslandShare ?? 0
        if max(whiteboard, island) >= cut {
            let place: LoopShowWhere = whiteboard >= island ? .whiteboard : .card
            return (place, ["named_place=\(place == .whiteboard ? "whiteboard" : "island")@\(Self.p(max(whiteboard, island)))",
                            "place=\(place.rawValue)"])
        }
        let drawn = [JevAnswers.NamedFormat.diagram, .chart, .table]
            .map { ($0.rawValue, p(.namedFormat, $0.rawValue)) }
            .max { $0.1 < $1.1 } ?? ("diagram", 0)
        let preview = p(.namedFormat, JevAnswers.NamedFormat.preview.rawValue)
        if max(drawn.1, preview) >= cut {
            let place: LoopShowWhere = preview > drawn.1 ? .card : .whiteboard
            return (place, ["named_format=\(place == .card ? "preview" : drawn.0)@\(Self.p(max(drawn.1, preview)))",
                            "place=\(place.rawValue)"])
        }
        let find = p(.purpose, JevAnswers.Purpose.findOnBoard.rawValue)
        let see = p(.purpose, JevAnswers.Purpose.seeThing.rawValue)
        let place: LoopShowWhere = find >= cut && find > see ? .find : see >= cut ? .card : .whiteboard
        return (place, ["named=none", "find_on_board=\(Self.p(find))", "see_thing=\(Self.p(see))",
                        "place=\(place.rawValue)"])
    }

    /// The voice says where the questions are and asks the current one again; the view moves to its field.
    func loopFindPlan<P: LoopPack>(_ pack: P, islandID: String?) -> Decide.TurnPlan {
        let current = pack.askedID.flatMap { id in pack.question(id).flatMap { $0.isOpen ? $0 : nil } }
            ?? pack.nextQuestion
        var made = loopPlan(budget: .oneAcknowledgingLine)
        if let islandID {
            let part = current.flatMap { q in pack.askable.firstIndex { $0.id == q.id } }.map(LoopCard.fieldBlockID(index:))
            made.actions.append(.show(Address(surface: islandID, part: part)))
        }
        made.voiceTask = LoopVoice.found(current)
        return made
    }

    /// The loop still owns the turn; a flow goes to the whiteboard, a mockup through `mockupRender`. The voice asks the current question again.
    func loopShowPlan<P: LoopPack>(_ pack: P, intent: String, words: String,
                                   place: LoopVoice.ShowPlace) -> Decide.TurnPlan {
        let current = pack.askedID.flatMap { id in pack.question(id).flatMap { $0.isOpen ? $0 : nil } }
            ?? pack.nextQuestion
        let request = QuestionLoop.showRequest(words: words, intent: intent, decisions: pack.decisions.map(\.what),
                                               current: current, place: place)
        switch place {
        case .card:
            // A screen's look goes through the one mockup path; the loop's card keeps its questions.
            var made = loopPlan(budget: .oneAcknowledgingLine)
            let mockup = mockupRender(request: request, words: words, context: "loop_show", into: &made)
            made.voiceTask = Self.mockupVoiceTask(mockup) + (current.map { " Then " + LoopVoice.ask($0) } ?? "")
            return made
        case .whiteboard:
            var made = held(request) { $0.whiteboard(target: nil) }
            made.loopSpeaks = true
            made.voiceBudget = .gistAndNudge
            made.voiceTask = LoopVoice.shownOnWhiteboard(words, current: current)
            return made
        }
    }

    /// The show handler's plan for `pack`: a find, a mockup (`mockupRender`)
    /// or a flow on the whiteboard.
    func loopShow<P: LoopPack>(_ pack: P, islandID: String?, intent: String, words: String,
                               _ reading: inout LoopTurnReading) -> Decide.TurnPlan {
        let shown = loopShowWhere()
        reading.details += shown.details
        switch shown.where {
        case .find: return loopFindPlan(pack, islandID: islandID)
        case .card: return loopShowPlan(pack, intent: intent, words: words, place: .card)
        case .whiteboard: return loopShowPlan(pack, intent: intent, words: words, place: .whiteboard)
        }
    }

    /// A check-in ("do you understand?"): one line, then the question
    /// asked last again. Nothing is parked.
    func loopCheckInTask<P: LoopPack>(_ pack: P) -> String {
        let current = pack.askedID.flatMap { id in pack.question(id).flatMap { $0.isOpen ? $0 : nil } }
            ?? pack.nextQuestion
        return LoopVoice.checkIn(current)
    }

    // MARK: Wait and send

    /// `says_wait` at `t.loopWait`. The one owner of the wait on every loop turn; `cancel` comes
    /// first.
    func loopWaits(pack: String) -> (fires: Bool, note: String) {
        let probability = answers?.saysWait
        let fires = (probability ?? 0) >= t.loopWait
        return (fires, "[canvas island-plan] loop wait pack=\(pack) says_wait=\(Self.p(probability)) cut=\(t.loopWait)"
                + " outcome=\(fires ? "wait" : "go-on")")
    }

    /// The voice's task when the loop waits: `answer` (if any) is recorded
    /// first, then nothing is asked.
    func loopWaitTask<P: LoopPack>(_ pack: P, answer: LoopAnswer?) -> String {
        var after = pack
        after.hold(answer)
        let question = answer.flatMap { pack.question($0.id ?? pack.askedID ?? "") }
        return LoopVoice.waiting(question, taken: question.flatMap { after.question($0.id)?.answer })
    }

    /// What a send asked for now does with `pack`.
    enum LoopSendKind {
        /// The questions are not written yet: it goes once they are.
        case whenReady
        /// The work cannot start without this answer (the project folder, where the change goes): it is asked first.
        case asksFirst(LoopQuestion)
        /// `picks` are the open questions that take Bicycle's recommendation.
        case now(picks: [LoopQuestion])
    }

    func loopSendKind<P: LoopPack>(_ pack: P) -> LoopSendKind {
        if !pack.planReady { return .whenReady }
        if let first = pack.askFirst { return .asksFirst(first) }
        return .now(picks: pack.openForSend)
    }

    /// The send option's probability at `t.loopSend` (a send is costly). A Send the brief press sends with no cut.
    func loopSendReading(pack: String, key: JevAnswers.Key, option: String, click: Bool) -> (sends: Bool, line: String) {
        if click { return (true, "[canvas island-plan] loop send pack=\(pack) source=click p_send=1 cut=none") }
        let probability = answers?.probabilities[key.rawValue]?[option]
        return ((probability ?? 0) >= t.loopSend,
                "[canvas island-plan] loop send pack=\(pack) source=jev \(key.rawValue).\(option)=\(Self.p(probability))"
                    + " cut=\(t.loopSend)")
    }

    /// Fixed words, read with no Jev. With no origin, the agent run first, then the brainstorm.
    func loopClick() -> Decide.TurnPlan? {
        guard let click = LoopClick(turn.text) else { return nil }
        let run = board.agentRun.flatMap { $0.isPreparing ? $0 : nil }
        let session = board.brainstorm.flatMap { $0.isPreparing ? $0 : nil }
        let fromBrainstorm = turn.origin.map { $0 == session?.islandID || $0 == session?.docID } ?? false
        if let run, !fromBrainstorm, let made = agentRunClick(run, click) { return made }
        if let session { return brainstormClick(session, click) }
        return nil
    }
}

extension Decide {
    /// A recited list on a loop turn is never cut to "There are N of them"; it is drawn as a flow. `nil` when no channel can draw.
    public static func loopListDrawing(items: [String], plan: TurnPlan, turn: Turn, board: BoardState,
                                       t: Thresholds, channels: ChannelRegistry) -> TurnPlan? {
        let rules = TurnRules(turn: turn, answers: nil, board: board, t: t, channels: channels,
                              source: plan.source, version: plan.version + 1, previous: plan)
        let drawn = rules.held(QuestionLoop.flowRequest(items)) { $0.whiteboard(target: nil) }
        let pieces = drawn.pieces.filter { if case .whiteboard = $0.content { true } else { false } }
        guard !pieces.isEmpty else { return nil }
        var made = plan
        made.version = plan.version + 1
        made.pieces += pieces
        made.actions += drawn.actions.filter { !plan.actions.contains($0) }
        made.planNotes.append("[canvas island-plan] loop list drawn items=\(items.count) place=whiteboard")
        return made
    }
}
