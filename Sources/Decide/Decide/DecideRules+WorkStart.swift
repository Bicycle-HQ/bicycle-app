import Foundation
import Base
import VoiceTurn

// Work is decided in levels, each answered once: is it work (the pooled work share against one
// bar), which task (`Decide.whichTask`), then how a new run starts (the routing band).

extension Decide.TurnRules {

    enum WorkStartDecision {
        case plan(Decide.TurnPlan)
        case handBack(note: String)
    }

    /// The kept probabilities of `which_action`, else the choice alone at its confidence.
    var whichActionProbabilities: [String: Double]? {
        guard let answers else { return nil }
        if let kept = answers.probabilities[JevAnswers.Key.whichAction.rawValue], !kept.isEmpty { return kept }
        return answers.whichAction.map { [$0.value: $0.confidence] }
    }

    // MARK: Eligibility: rules propose

    /// Loop-pack work routes on `agent_can_start`: below `agentStartsAsk` brainstorm, up to
    /// `agentStartsAct` ask "brainstorm or one-shot?", else agent run.
    enum WorkRulingBand: String {
        case outOfScope = "out_of_scope"
        case brainstorm
        case ask
        case agentRun = "agent_run"
    }

    /// The share Jev's `skill` gives the brainstorm and agent run packs together, `nil` when
    /// neither is installed.
    var loopPackShare: Double? {
        let packs = [brainstormPack, agentRunPack].compactMap { $0 }.map { PresentationSkill.normalisedID($0.id) }
        guard !packs.isEmpty, let skill = answers?.skill else { return nil }
        guard let probabilities = answers?.probabilities[JevAnswers.Key.skill.rawValue], !probabilities.isEmpty else {
            return packs.contains(PresentationSkill.normalisedID(skill.value)) ? skill.confidence : 0
        }
        return probabilities.reduce(0) { sum, entry in
            packs.contains(PresentationSkill.normalisedID(entry.key)) ? sum + entry.value : sum
        }
    }

    var workRulingBand: WorkRulingBand {
        guard turn.source != .click, !loopLive, brainstormPack != nil, agentRunPack != nil,
              let share = loopPackShare, share >= t.choiceConfidenceFloor else { return .outOfScope }
        guard let starts = answers?.agentCanStart, starts < t.agentStartsAct else { return .agentRun }
        if starts < t.agentStartsAsk { return .brainstorm }
        return heardWords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .agentRun : .ask
    }

    var workRulingRead: String {
        "agent_can_start=\(Self.p(answers?.agentCanStart)) ask_cut=\(t.agentStartsAsk) act_cut=\(t.agentStartsAct)"
            + " loop_pack_share=\(Self.p(loopPackShare)) scope_floor=\(t.choiceConfidenceFloor)"
            + " band=\(workRulingBand.rawValue)"
    }

    /// A held "What should the agent do?" is answered only on the held-offer path (`heldOfferReply`).
    var earlierRequestToSend: String? { board.earlierRequest.flatMap { $0.isEmpty ? nil : $0 } }

    /// Board facts only: the same set on the pause call, the final call, and the set Jev is shown. The L4 details are read only by the chosen action's builder.
    var workStartBoardEligible: [String] {
        var eligible = [Decide.ActionCatalogue.handBack, "answer_now_go_deeper", "offer_agent", "dispatch", "ask_task"]
        if !loopLive, brainstormPack != nil {
            eligible += ["ask_brainstorm_or_one_shot", "open_brainstorm"]
        }
        if !loopLive, agentRunPack != nil { eligible.append("open_agent_run") }
        if earlierRequestToSend != nil { eligible.append("send_earlier_request") }
        if !board.openTasks.isEmpty { eligible.append("add_to_named_task") }
        if !board.openTasks.isEmpty || board.recentlyFinishedTask { eligible.append("extend_sent_work") }
        if !board.openTasks.isEmpty || heldRouteBrief != nil || sendAgentOfferHeld {
            eligible.append("steer")
        }
        return eligible
    }

    var heldRouteBrief: String? {
        if case let .route(_, brief)? = board.pendingOffer?.kind { return brief }
        return nil
    }

    var sendAgentOfferHeld: Bool {
        if case .sendAgent? = board.pendingOffer?.kind { true } else { false }
    }

    // MARK: The decision

    func rankWorkStart() -> WorkStartDecision {
        // A loop action here was not taken where the loop rules stand, so the turn is answered.
        let ranking = actionRanking
        var note = ranking.traceLine(group: "work_start")
        // While a pack is held, `pack_layer` decides depth only, before the ranking.
        if ranking.outcome != .unanswered, !asksForWorkNow, let held = packDepth() {
            let line = held.line
            switch held.depth {
            case let .go(made): return .plan(noted(made, line))
            case let .ask(asked): return .plan(noted(asked, line))
            case .answer, .pass: note += " | " + line
            }
        }
        switch ranking.outcome {
        case .unanswered:
            return .handBack(note: note)
        case let .take(key):
            return builtAction(key, ranking, note: note)
        case let .belowFloor(key):
            if Decide.ActionCatalogue.answerKeys.contains(key) {
                return .plan(noted(answerBelowFloor(key), note))
            }
            if Decide.ActionCatalogue.workKeys.contains(key) {
                var made = buildAnswer(Decide.ActionCatalogue.handBack)
                made.planNotes.append(workLevelLine(ranking, outcome: "answer"))
                return .plan(noted(made, note))
            }
            if Decide.ActionCatalogue.showKeys.contains(key) {
                return .plan(noted(askToChoose(key, Decide.ActionCatalogue.handBack), note))
            }
            return .handBack(note: note)
        }
    }

    func builtAction(_ key: String, _ ranking: Decide.WhichActionRanking, note: String) -> WorkStartDecision {
        switch key {
        // The show level said yes: forms by share; a look whose show rule finds nothing gives way to the next.
        case _ where Decide.ActionCatalogue.visualKeys.contains(key):
            let forms = ranking.mergedEntry("show").map { entry in
                entry.formOrder.sorted { (entry.forms[$0] ?? 0) > (entry.forms[$1] ?? 0) }
            } ?? [key]
            var tried: [String] = []
            for form in forms {
                if Decide.ActionCatalogue.pictureKeys.contains(form) { return .plan(pictureAnswer(ranking, note: note)) }
                if let made = buildShow(form) {
                    let by = tried.isEmpty ? "share" : "share_after:" + tried.joined(separator: "/")
                    return .plan(noted(made, Decide.WhichActionRanking.formPicked(note, group: "show", form: form, by: by)))
                }
                tried.append(form)
            }
            return .handBack(note: note + " rule_found_nothing=\(tried.joined(separator: ","))")
        case _ where Decide.ActionCatalogue.workKeys.contains(key):
            return .plan(startWork(ranking, note: note))
        case _ where Decide.ActionCatalogue.answerKeys.contains(key):
            return .plan(noted(buildAnswer(key), note))
        case _ where Decide.ActionCatalogue.showKeys.contains(key):
            guard let made = buildShow(key) else {
                return .handBack(note: note + " rule_found_nothing=\(key)")
            }
            return .plan(noted(made, note))
        // Loop and document actions are taken at their own places; one that reaches here had nothing to act on.
        default:
            return .handBack(note: note)
        }
    }

    /// A plan that already carries a `[canvas rank]` line keeps only that line.
    func noted(_ plan: Decide.TurnPlan, _ note: String) -> Decide.TurnPlan {
        if plan.planNotes.contains(where: Decide.isActionRankLine) { return plan }
        var made = plan
        made.planNotes.append(note)
        return made
    }

    /// Place: what the person said or did first; else form shares, asking "draw it, or an island?"
    /// on a collision.
    func pictureAnswer(_ ranking: Decide.WhichActionRanking, note: String) -> Decide.TurnPlan {
        guard let entry = ranking.mergedEntry("show") else {
            return noted(buildAnswer(Decide.ActionCatalogue.handBack), note)
        }
        typealias Place = Decide.PlaceRanking.Place
        let drawLeads = (entry.forms["draw"] ?? 0) >= (entry.forms["island_answer"] ?? 0)
        var inputs = placeInputs()
        inputs.eligible = inputs.eligible.filter { place in
            place == .whiteboard ? entry.forms["draw"] != nil : entry.forms["island_answer"] != nil
        }
        inputs.fallbacks = inputs.fallbacks.filter { $0.0 == .pointed || $0.0 == .collaborate }
        var placed = Decide.PlaceRanking.rank(inputs, t: t)
        if placed.outcome == .unplaced {
            let way = explainSelection().explanation
            let home: Place = way.map { Decide.wayPlace($0) == .island ? Place.newIsland : .whiteboard }
                ?? (drawLeads ? .whiteboard : .newIsland)
            placed = Decide.PlaceRanking.byShares(draw: entry.forms["draw"], island: entry.forms["island_answer"],
                                                  home: home, t: t)
        }
        let by = "place:" + placed.evidence.rawValue
        let placeLine = placed.traceLine(group: "picture")
        func named(_ made: Decide.TurnPlan, _ picked: String) -> Decide.TurnPlan {
            var made = made
            made.placeLine = placeLine
            return noted(made, Decide.WhichActionRanking.formPicked(note, group: "picture", form: picked, by: by))
        }
        let form: String
        switch placed.outcome {
        case let .collision(top, second):
            return named(placeAsk(top, second), "ask")
        case let .take(place):
            form = place == .whiteboard ? "draw" : "island_answer"
        case .unplaced:
            form = drawLeads ? "draw" : "island_answer"
        }
        let floor = Decide.ActionCatalogue.action(form)?.floor.value(t) ?? 0
        guard entry.share >= floor else { return named(answerBelowFloor(form), "below_floor:\(form)") }
        return named(buildAnswer(form), form)
    }

    // MARK: Work: which task, then how a new run starts

    /// The work level said yes. A held route question takes a route reply; else the which-task level
    /// joins a task or starts a new run, and its answer is written on the plan.
    func startWork(_ ranking: Decide.WhichActionRanking, note: String) -> Decide.TurnPlan {
        let level = workLevelLine(ranking, outcome: "act")
        if var made = heldRouteReply() {
            made.planNotes.append(level)
            return noted(made, note)
        }
        let words = [board.mergedRequest, turn.text].compactMap { $0 }.joined(separator: " ")
        guard let task = Decide.whichTask(turn: turn, answers: answers, board: board, isWork: true, words: words,
                                          t: t) else { return noted(newRun(ranking), note) }
        var made: Decide.TurnPlan
        let outcome: String
        if case let .join(_, label) = task.route {
            let joined = joinTask(label, low: task.low, ranking)
            made = joined.plan
            outcome = joined.outcome
        } else {
            made = newRun(ranking)
            outcome = task.route.traceName
        }
        made.planNotes.append(level)
        made.planNotes.append("[canvas level] which_task " + task.line + " outcome=\(outcome)")
        if Decide.sendsWork(made) {
            made.boardTask = task.route
            made.taskRouteLine = task.line
        }
        return noted(made, note)
    }

    /// Words for the joined task go to its running agent, else continue the work just finished, else
    /// start a new run in it. Unsure, with an agent running, the level asks its own question.
    func joinTask(_ label: String, low: Bool,
                  _ ranking: Decide.WhichActionRanking) -> (plan: Decide.TurnPlan, outcome: String) {
        let agents = board.openTasks.filter { $0.taskLabel == label }
        let surfaces = Set(turn.anchors.map(\.surface))
        let pointed = agents.last { agent in agent.anchors.contains { surfaces.contains($0.surface) } }
        if let running = pointed ?? agents.last {
            if low { return (askAddToTaskOrNew(running), "ask_add_to_task_or_new") }
            return (sendToTask(running), "send_to_running")
        }
        if board.recentlyFinishedTask { return (extendSent(board.recentlyFinishedTaskID), "extend_finished") }
        return (newRun(ranking), "new_run_in_task")
    }

    /// How a new run starts: an acting form Jev named over its own floor, else the routing band.
    /// Question forms never win here; the band's ask range owns the one question.
    func newRun(_ ranking: Decide.WhichActionRanking) -> Decide.TurnPlan {
        let acting = Decide.ActionCatalogue.newWorkKeys.subtracting(Decide.ActionCatalogue.questionKeys)
        let shares = ranking.rescaled.filter { acting.contains($0.key) }
        func floor(_ key: String) -> Double { Decide.ActionCatalogue.action(key)?.floor.value(t) ?? 0 }
        let clear = shares.filter { $0.value > 0 && $0.value >= floor($0.key) }.max { $0.value < $1.value }
        let band = workRulingBand
        let changes = answers?.changesProject
        let lookup = changes.map { $0 < t.changesProjectCut } ?? false
        var form: String
        var by: String
        if let clear {
            (form, by) = (clear.key, "clear_share")
        } else if let specified = answers?.taskSpecified, specified < t.taskSpecified {
            (form, by) = ("ask_task", "task_unstated")
        } else if band == .brainstorm {
            (form, by) = ("open_brainstorm", "ruling_band")
        } else if band == .ask {
            (form, by) = ("ask_brainstorm_or_one_shot", "ruling_band")
        } else if band == .agentRun, !lookup {
            (form, by) = ("open_agent_run", "ruling_band")
        } else if lookup, (answers?.taskAction?.value ?? .new) == .new, answerNowGoDeeper() != nil {
            (form, by) = ("answer_now_go_deeper", band == .agentRun ? "ruling_band_lookup" : "question")
        } else {
            (form, by) = ("dispatch", band == .agentRun ? "ruling_band_lookup" : "act")
        }
        var made = buildForm(form, by: by)
        made.planNotes.append("[canvas level] start"
            + " shares=\(shares.map { "\($0.key)=\(String(format: "%.2f", $0.value))" }.joined(separator: ","))"
            + " task_specified=\(Self.p(answers?.taskSpecified)) cut=\(t.taskSpecified)"
            + " changes_project=\(Self.p(changes)) cut=\(t.changesProjectCut) \(workRulingRead)"
            + " form=\(form) by=\(by)")
        return made
    }

    /// The one owner that adds background work beside the turn's foreground plan, read from
    /// `also_background_work`. Called once after `decide()`.
    func withBackgroundWork(_ plan: Decide.TurnPlan) -> Decide.TurnPlan {
        guard let also = answers?.alsoBackgroundWork, turn.source != .click, !recallKeepsWorkOut else { return plan }
        switch plan.intent {
        case .answer, .show, .present, .control: break
        default: return plan
        }
        let read = "[canvas work-start] also_background_work=\(Self.f(also)) bar=\(Self.f(Decide.workBar(t)))"
        var made = plan
        if let held = Decide.guideHeldWork(plan) {
            made.planNotes.append(read + " outcome=none why=plan_starts_work(\(held))")
        } else if also >= Decide.workBar(t) {
            made.actions.append(.dispatch(Decide.TaskRef(task: nil, action: .new)))
            made.planNotes.append(read + " outcome=dispatch_beside_\(plan.intent.traceName)")
        } else {
            made.planNotes.append(read + " outcome=none why=below_cut")
        }
        return made
    }

    /// The work level's answer: the pooled work share against its one bar.
    func workLevelLine(_ ranking: Decide.WhichActionRanking, outcome: String) -> String {
        "[canvas level] work=\(Self.p(ranking.workShare)) bar=\(Self.f(Decide.workBar(t)))"
            + " unsure_band=\(t.unsureBand.rawValue) outcome=\(outcome)"
    }

    func buildForm(_ form: String, by: String) -> Decide.TurnPlan {
        switch form {
        case "open_brainstorm":
            let explicit = by == "clear_share"
            return brainstormOpenPlan(by: explicit ? .explicit : .routed,
                                      outcome: explicit ? "brainstorm(explicit)" : "brainstorm") ?? dispatch()
        case "open_agent_run":
            // A lookup never opens the agent run.
            if let changes = answers?.changesProject, changes < t.changesProjectCut { return dispatch() }
            guard var made = agentRunOpenPlan(request: heardWords) else { return dispatch() }
            made.planNotes.append(workRouteLine("agent-run"))
            return made
        case "ask_brainstorm_or_one_shot":
            return brainstormOrOneShotAsk() ?? dispatch()
        default:
            return build(form)
        }
    }

    func brainstormOrOneShotAsk() -> Decide.TurnPlan? {
        let request = heardWords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, brainstormPack != nil else { return nil }
        let asked = Decide.Line.brainstormOrOneShot
        var made = said(asked, offer: Decide.Offer(asked: asked, kind: .brainstormOrOneShot(request: request)))
        made.planNotes.append(workRouteLine("ask"))
        return made
    }

    // MARK: Building the chosen action

    /// An acting new-run form; anything else sends new work.
    func build(_ key: String) -> Decide.TurnPlan {
        switch key {
        case "answer_now_go_deeper":
            return questionAnsweredNow() ?? dispatch()
        case "ask_task":
            return unclearWork(subjectSends: false)
        case "send_earlier_request":
            guard let earlier = earlierRequestToSend else { return dispatch() }
            return dispatch(earlier: earlier)
        default:
            return dispatch()
        }
    }

    // MARK: Words for a running agent

    /// `task_action` refine and reroute, by level probability.
    var taskActionShares: (refine: Double?, reroute: Double?) {
        let top = answers?.taskAction.map { ($0.value.rawValue, $0.confidence) }
        return (probability(.taskAction, Decide.TaskAction.refine.rawValue, top: top),
                probability(.taskAction, Decide.TaskAction.reroute.rawValue, top: top))
    }

    /// Reroute on top of `task_action` moves the agent's work; anything else is words for it.
    func sendToTask(_ running: Decide.BoardState.OpenTask) -> Decide.TurnPlan {
        let (refineP, rerouteP) = taskActionShares
        let reroutes = (rerouteP ?? 0) > (refineP ?? 0)
        var made = reroutes ? rerouteTask(running.id) : refineTask(running)
        made.planNotes.append("[canvas work-start] to_task task_action_refine=\(Self.p(refineP))"
            + " task_action_reroute=\(Self.p(rerouteP)) task=\(running.id.uuidString.prefix(8))"
            + " running=\(board.openTasks.count) form=\(reroutes ? "reroute" : "refine")")
        return made
    }

    /// With nothing running, a held route question or "send an agent?" takes words that name a
    /// route (`task_action` reroute on top).
    func heldRouteReply() -> Decide.TurnPlan? {
        let (refineP, rerouteP) = taskActionShares
        guard board.openTasks.isEmpty, (rerouteP ?? 0) > (refineP ?? 0) else { return nil }
        if let heldRoute = heldRouteBrief, !heldRoute.isEmpty {
            return dispatch(brief: heldRoute)
        }
        return sendAgentOfferHeld ? rerouteTask(nil) : nil
    }

    /// The task and its new route are decided here and carried by the turn record.
    func rerouteTask(_ task: UUID?) -> Decide.TurnPlan {
        var ref = Decide.TaskRef(task: task, action: .reroute)
        ref.route = VoiceTool.backgroundRoute(in: Decide.Words.backgroundRouteFields(in: turn.text))
        return plan(.work(ref), pieces: [], budget: .none, actions: [.reroute(ref)])
    }

    /// Sent mid-run when the harness takes messages, else queued for its next run. An unsent brief that could take the words is asked about first.
    func refineTask(_ running: Decide.BoardState.OpenTask) -> Decide.TurnPlan {
        if let asked = askBriefOrTask(running.id) { return asked }
        var ref = Decide.TaskRef(task: running.id, action: .refine)
        ref.voiceSaysReceipt = true
        var made = plan(.work(ref), pieces: [voice()], budget: .short, actions: [.send(ref)])
        let name = running.taskLabel ?? Self.shortTitle(running.brief)
        // The refine goes after the reply, so the goal claims no timing.
        made.voiceTask = "The person's words correct or add to the work of the background agent on \"\(name)\"."
            + " Bicycle passes them to that agent. In one short sentence of your own, say that you passed them"
            + " on. Do not say when the agent will use it, do not say what the agent will find, do not answer the"
            + " request yourself, and do not ask a question."
        return made
    }

    func extendSent(_ task: UUID?) -> Decide.TurnPlan {
        if let plan = askBriefOrTask(task) { return plan }
        let ref = Decide.TaskRef(task: task, action: .refine)
        return plan(.work(ref), pieces: [], budget: .none, actions: [.send(ref)])
    }

    // MARK: The asks

    /// The which-task level's own question: add to this task, or start new?
    func askAddToTaskOrNew(_ task: Decide.BoardState.OpenTask) -> Decide.TurnPlan {
        let name = task.taskLabel ?? Self.shortTitle(task.brief)
        let asked = Decide.Line.addToTaskOrNew(name)
        return said(asked, offer: Decide.Offer(asked: asked, kind: .addToTaskOrNew(task: task.id, request: turn.text)))
    }

    /// A close call between two actions. Against the spoken answer, answer now and hold the pack's next layer;
    /// between two places, ask by place; asked again, take the top.
    func askToChoose(_ top: String, _ second: String, request: String? = nil, again: Bool = false) -> Decide.TurnPlan {
        let words = (request ?? heardWords).trimmingCharacters(in: .whitespacesAndNewlines)
        if again { return chosenAction(top, request: words) }
        let pair = Set([top, second])
        if pair.contains(Decide.ActionCatalogue.handBack) {
            // An answer against a drawing is the drawing's own ask.
            var made = pair.contains("draw") ? answerBelowFloor("draw") : buildAnswer(Decide.ActionCatalogue.handBack)
            if made.offer == nil { made.offer = nextLayerOffer }
            return made
        }
        let options = Decide.ActionCatalogue.choiceOptions(top, second)
        let named = options.prefix(2).map(Decide.spokenName).joined(separator: ", or ")
        // The voice task is the whole instruction; budget `.none` would keep the voice silent.
        var made = plan(.answer, pieces: [voice()], budget: .short,
                        offer: Decide.Offer(asked: "Which one: " + options.map(\.label).joined(separator: "; ") + "?",
                                            kind: .chooseAction(first: top, second: second, request: words), choices: options))
        made.voiceTask = "Do not answer the request yet: \"\(words)\". Ask the person one short question, in your own"
            + " words, that names only these two choices: \(named). Name no other choice. Say nothing before"
            + " the question: no lead-in, no apology, no reason for asking. Then stop and wait for the answer."
        return made
    }
}
