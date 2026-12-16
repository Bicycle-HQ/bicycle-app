import Foundation
import Base
import VoiceTurn

// Replies to a loop's held offer are a fixed layer (L2); loop actions rank with every other action
// in `which_action` (L3).

extension Decide.TurnRules {

    enum LoopDecision {
        case plan(Decide.TurnPlan)
        case goOn
    }

    // MARK: Eligibility: rules propose

    enum ParkedLoop {
        case agentRun(AgentRunSession)
        case brainstorm(BrainstormSession)
        case decision(DecisionSession)
    }

    var parkedLoop: ParkedLoop? {
        if let run = board.agentRun, run.paused, run.isPreparing { return .agentRun(run) }
        if let session = board.brainstorm, session.paused, session.isPreparing { return .brainstorm(session) }
        if let session = board.decision, session.paused, session.isPreparing { return .decision(session) }
        return nil
    }

    /// Board facts only; the loop's move and Jev's `skill` pick are read later by the builders.
    var loopBoardEligible: [String] {
        var eligible: [String] = []
        if loopLive || decisionLive { eligible.append("continue_loop") }
        if parkedLoop != nil { eligible.append("resume_loop") }
        if !loopLive, !decisionLive, decisionPack != nil { eligible.append("open_decision") }
        return eligible
    }

    /// The same on the pause and final call, and the options Jev is shown.
    var boardEligible: [String] {
        workStartBoardEligible + loopBoardEligible + documentBoardEligible + showBoardEligible + answerBoardEligible
    }

    /// On the pass after a recall no work action is proposed.
    var actionEligible: [String] {
        guard answers != nil else { return [] }
        let all = boardEligible
        guard recallKeepsWorkOut else { return all }
        return all.filter { !(Decide.ActionCatalogue.action($0)?.startsWork ?? false) }
    }

    var actionRanking: Decide.WhichActionRanking {
        Decide.WhichActionRanking.rank(whichActionProbabilities, eligible: actionEligible, t: t)
    }

    /// `open_brainstorm` is taken at the work-start place instead (`startWork`).
    func takenAtLoops(_ key: String) -> Bool {
        Decide.ActionCatalogue.loopKeys.contains(key)
    }

    // MARK: L2: replies to a held loop offer

    func loopOfferReply() -> Decide.TurnPlan? {
        if let made = dropLoopOfferReply() { return made }
        if let made = agentRunOfferFirst() { return noted(made, offerReplyLine("accept_offer", "agent_run_offer")) }
        if let made = chosenActionReply() { return made }
        if let made = chosenIslandReply() { return made }
        if let made = decideForkOfferFirst() { return noted(made, offerReplyLine("open_decision", "decide_fork")) }
        if let made = brainstormOfferAnswer() {
            return noted(made, offerReplyLine(made.offer == nil ? "brainstorm_or_one_shot_choice" : "ask_again",
                                              "brainstorm_or_one_shot"))
        }
        return nil
    }

    func offerReplyLine(_ action: String, _ offer: String) -> String {
        "[canvas rank] layer=L2 group=loops offer=\(offer)"
            + " accepts_pending_offer=\(Self.p(answers?.acceptsPendingOffer)) cut=\(t.acceptsPendingOffer)"
            + " outcome=take:\(action)"
    }

    /// The turn asks for a ranked action other than a plain answer.
    var asksForRankedAction: Bool {
        rankedTake.map { !Decide.ActionCatalogue.plainAnswerKeys.contains($0) } ?? false
    }

    /// A decline yields the held question to the work the turn asks for.
    func rankedOverHeldOffer(_ line: String) -> Decide.TurnPlan? {
        guard asksForRankedAction else { return nil }
        return noted(answering(.decline, rankedActionLayer()), line)
    }

    /// A reply naming neither option but replying to the offer is asked again; any other turn goes on.
    func chosenActionReply() -> Decide.TurnPlan? {
        guard turn.source != .click, case let .chooseAction(first, second, request)? = board.pendingOffer?.kind,
              let answers else { return nil }
        let key = answers.offerChoice.map { Decide.ActionCatalogue.normalised($0.value) }
        let probability = jevProbability(.offerChoice, answers.offerChoice)
        let floor = Decide.agentRunRecommendationFloor
        func line(_ outcome: String) -> String {
            "[canvas rank] layer=L2 group=choose offer=choose_action:\(first)/\(second)"
                + " offer_choice=\(key ?? "unanswered")@\(Self.p(probability)) cut=\(floor)"
                + " accepts_pending_offer=\(Self.p(answers.acceptsPendingOffer)) cut=\(t.acceptsPendingOffer)"
                + " outcome=\(outcome)"
        }
        let offered = Decide.ActionCatalogue.choiceOptions(first, second).map(\.key)
        if let key, (probability ?? 0) >= floor, offered.contains(key) {
            return noted(answering(.accept, chosenAction(key, request: request)), line("take:\(key)"))
        }
        guard repliesToOffer else {
            Trace.line(line("other-turn"))
            return nil
        }
        return noted(askToChoose(first, second, request: request, again: true), line("ask-again"))
    }

    func chosenAction(_ key: String, request: String) -> Decide.TurnPlan {
        var rules = self
        rules.turn.text = request
        switch key {
        case Decide.ActionCatalogue.handBack:
            var made = rules.plan(.answer, pieces: [rules.voice()], budget: .full)
            made.voiceTask = "The person chose to have this answered now, with no agent: \"\(request)\". Answer it."
            return made
        case _ where Decide.ActionCatalogue.answerKeys.contains(key):
            return rules.buildAnswer(key)
        case "dispatch":
            return dispatch(brief: request)
        case "open_brainstorm":
            return brainstormOpenPlan(request: request, by: .offer, outcome: "brainstorm(chosen)") ?? rules.build(key)
        case "open_agent_run":
            return agentRunOpenPlan(request: request) ?? rules.build(key)
        case "open_decision":
            return decisionOpenPlan(request: request, by: .explicit) ?? rules.build(key)
        case "ask_brainstorm_or_one_shot":
            let asked = Decide.Line.brainstormOrOneShot
            return said(asked, offer: Decide.Offer(asked: asked, kind: .brainstormOrOneShot(request: request)))
        case "continue_loop", "resume_loop":
            return rules.buildLoop(key) ?? rules.chosenAction(Decide.ActionCatalogue.handBack, request: request)
        case _ where Decide.ActionCatalogue.documentKeys.contains(key):
            return rules.buildDocument(key) ?? rules.chosenAction(Decide.ActionCatalogue.handBack, request: request)
        case "pack_next_layer":
            return rules.heldPackFollowUp() ?? rules.nextLayerPlan()
                ?? rules.chosenAction(Decide.ActionCatalogue.handBack, request: request)
        case "walk" where Self.heldPack(board) != nil:
            return rules.buildShow(key) ?? rules.packWhiteboardWalkPlan()
                ?? rules.chosenAction(Decide.ActionCatalogue.handBack, request: request)
        case _ where Decide.ActionCatalogue.showKeys.contains(key):
            return rules.buildShow(key) ?? rules.chosenAction(Decide.ActionCatalogue.handBack, request: request)
        default:
            return rules.build(key)
        }
    }

    // MARK: L3: the loop actions

    func rankLoops() -> LoopDecision {
        let ranking = actionRanking
        let note = ranking.traceLine(group: "loops")
        switch ranking.outcome {
        case .unanswered:
            return .goOn
        case let .take(key):
            guard takenAtLoops(key), let made = buildLoop(key) else { return .goOn }
            return .plan(noted(made, note))
        case let .belowFloor(key):
            guard takenAtLoops(key) else { return .goOn }
            return .plan(noted(askToChoose(key, Decide.ActionCatalogue.handBack), note))
        }
    }

    /// `nil` when the live loop hands the turn on (a stop, a question about something else).
    func buildLoop(_ key: String) -> Decide.TurnPlan? {
        switch key {
        case "continue_loop":
            return agentRunTurn() ?? brainstormTurn() ?? decisionTurn()
        case "resume_loop":
            switch parkedLoop {
            case let .agentRun(run)?: return agentRunResumePlan(run)
            case let .brainstorm(session)?: return brainstormResumePlan(session)
            case let .decision(session)?: return decisionResumePlan(session, source: "which_action")
            case nil: return nil
            }
        case "open_decision":
            var made = decisionOpenPlan(by: .explicit)
            made?.planNotes.append("[canvas island-plan] decision open skill=\(answers?.skill.map { "\($0.value)@\(String(format: "%.2f", $0.confidence))" } ?? "none")"
                                   + " floor=\(PresentationSkill.confidenceFloor) outcome=decision(explicit)")
            return made
        case "open_brainstorm":
            return brainstormOpenPlan(by: .explicit, outcome: "brainstorm(explicit)")
        default:
            return nil
        }
    }
}

extension Decide {
    /// Board facts only, so the pause and final calls show Jev the same `which_action` options; an option the rules do not propose has its share dropped.
    public static func eligibleActions(board: BoardState, browsesWeb: Bool,
                                       channels: ChannelRegistry = .shipped) -> [String] {
        var t = Thresholds.shipped
        t.browsesWebByVoice = browsesWeb
        let turn = Turn(id: UUID(), text: "", source: .speech)
        let rules = TurnRules(turn: turn, answers: nil, board: board, t: t, channels: channels, source: .final,
                              version: 1, previous: nil)
        let proposed = Set(rules.boardEligible + [ActionCatalogue.handBack])
        return ActionCatalogue.all.map(\.key).filter(proposed.contains)
    }
}
