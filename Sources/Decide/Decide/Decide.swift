import Foundation
import Base
import VoiceTurn

extension Decide {

    public static func plan(_ input: DecideInput, _ board: BoardState, _ t: Thresholds,
                            channels: ChannelRegistry) -> TurnPlan {
        var made = planCore(input, board, t, channels: channels)
        if case let .turn(turn, _, _, _) = input {
            made.holdsView = holdsView(made, turn: turn, board: board)
            // The view stays, so the voice says where the result is, even on a turn that said nothing.
            if made.holdsView, made.voiceBudget == .none {
                made.voiceBudget = .oneAcknowledgingLine
                if !made.pieces.contains(where: { $0.content == .voice }) {
                    made.pieces.append(Piece(id: "voice", channel: channels.best(for: [])?.id ?? StandardChannel.voice.id,
                                             content: .voice))
                }
            }
        }
        if DecideRecording.enabled, case let .turn(turn, answers, moment, previous) = input {
            DecideRecording.record(turn: turn, answers: answers, moment: moment, previous: previous, board: board,
                                   thresholds: t, channels: channels.channels.map(\.id), plan: made)
        }
        return made
    }

    /// Typing, or a live skill card in view, means the person is working there; a result landing
    /// elsewhere leaves the view where it is.
    static func holdsView(_ plan: TurnPlan, turn: Turn, board: BoardState) -> Bool {
        let cards = [board.brainstorm.flatMap { $0.isLive ? $0.islandID : nil },
                     board.agentRun.flatMap { $0.isLive ? $0.islandID : nil },
                     board.decision.flatMap { $0.isLive ? $0.islandID : nil }].compactMap { $0 }
        let onCard = board.islandInView.map { cards.contains($0) } ?? false
        guard turn.typed || onCard, let lands = plan.resultLands else { return false }
        return lands.place.map { $0.surface != board.islandInView } ?? true
    }

    static func planCore(_ input: DecideInput, _ board: BoardState, _ t: Thresholds,
                         channels: ChannelRegistry) -> TurnPlan {
        let capabilities = board.capabilities
        guard case let .turn(turn, jevAnswers, moment, previous) = input,
              !capabilities.hasAgents || !capabilities.hasSources else {
            return planAll(input, board, t, channels: channels)
        }
        // A host without agents or sources reads the turn as a question; a plan needing what it lacks is answered by the voice alone.
        let read = jevAnswers.map { readable($0, by: capabilities) }
        let made = planAll(.turn(turn, read, moment: moment, previous: previous), board, t, channels: channels)
        guard let missing = missingCapability(made, capabilities) else { return made }
        // A plan whose only missing want is the dispatch step keeps its island plan without that
        // step.
        if missing == "dispatch" {
            var kept = made
            kept.actions.removeAll { if case .dispatch = $0 { true } else { false } }
            if missingCapability(kept, capabilities) == nil {
                kept.planNotes.append("[canvas island-plan] capability gate: dispatch dropped"
                                      + " (agents=\(capabilities.hasAgents)); island plan kept")
                return kept
            }
        }
        let rules = TurnRules(turn: turn, answers: nil, board: board, t: t, channels: channels,
                              source: made.source, version: made.version, previous: previous)
        var answer = rules.voiceOnly(.full)
        answer.planNotes = made.planNotes + ["[canvas island-plan] capability gate: \(missing) needs what this host lacks"
                                             + " (agents=\(capabilities.hasAgents) sources=\(capabilities.hasSources));"
                                             + " answered by the voice"]
        return answer
    }

    static func planAll(_ input: DecideInput, _ board: BoardState, _ t: Thresholds,
                        channels: ChannelRegistry) -> TurnPlan {
        switch input {
        case let .turn(turn, jevAnswers, moment, previous):
            let answers = typedNeverNoise(turn, jevAnswers)
            let rules = TurnRules(turn: turn, answers: answers, board: board, t: t, channels: channels,
                                  source: answers == nil ? .app : moment,
                                  version: (previous?.version ?? 0) + 1, previous: previous)
            // The pack's deep work, then background work the person asked for, attached once here,
            // whatever rule made the plan.
            var plan = notAskedAgain(rules.withBackgroundWork(rules.withPackDeepWork(rules.decide())), board: board)
            plan.act = rules.personAct
            if answers != nil { plan.planNotes.append(rules.personActLine) }
            // A decline of the ask to draw ends when Jev says the subject changed.
            if plan.drawDecline == nil, let declined = board.drawDeclinedSubject, rules.subjectChanged {
                plan.drawDecline = .expire
                plan.planNotes.append("[canvas island-plan] route=ask_draw decline expired"
                                      + " subject=\"\(declined.prefix(60))\" continues_subject=new")
            }
            // When a picture is drawn this turn, the voice gives the gist and the picture explains.
            if plan.intent == .answer, plan.voiceBudget == .full, plan.pieces.contains(where: {
                switch $0.content { case .island, .whiteboard: true; default: false }
            }) {
                plan.voiceBudget = .gistAndNudge
            }
            // Every reply-to-offer plan answers the held offer, however it was made.
            if plan.answersOffer == nil, case let .offerReply(reply) = plan.intent { plan.answersOffer = reply }
            // Work sent while a work ask waits is that ask's answer.
            if plan.answersOffer == nil, board.pendingOffer?.answeredByWork == true, plan.actions.contains(where: {
                switch $0 {
                case .dispatch, .send, .reroute: true
                default: false
                }
            }) {
                plan.answersOffer = .accept
            }
            if plan.answersOffer != nil { plan.answeredOffer = board.pendingOffer }
            // A list answer on an island has the voice name its items.
            if plan.intent == .answer, plan.answersOnIsland, let shape = answers?.answerShape,
               shape.value == .list, shape.confidence >= t.choiceConfidenceFloor {
                plan.namesListItems = true
            }
            // A process answer on a new island ends on the offer to walk it; not on a skill pack's
            // island (unless `endings: generic`), nor when the answer is known uncovered.
            let knownUncovered = plan.grounding == .uncovered && answers?.contextCoverage != nil
            if plan.intent == .answer, plan.placement == .newIsland, plan.offer == nil, !plan.namesListItems,
               !knownUncovered, !plan.specificUncovered,
               plan.authorSkill.flatMap({ PresentationSkillRegistry.shared.skill($0) })
                   .map({ $0.isGeneral || $0.presentation.keepsGenericEndings }) ?? true,
               plan.voiceBudget == .gistAndNudge, let shape = answers?.answerShape, shape.value == .process,
               shape.confidence >= t.choiceConfidenceFloor,
               let island = plan.pieces.first(where: { if case .island = $0.content { true } else { false } }),
               let root = island.reserved {
                plan.offer = Offer(asked: Line.walkFlowchart, kind: .walkFlowchart(root: root))
            }
            // An agent reviewing the PR in play, with no map shown, ends on "Want a map of it
            // too?".
            if turn.source != .click, plan.offer == nil, let pr = board.pullRequest, pr.mapOnBoard == nil,
               let reviews = answers?.reviewsPullRequest, reviews >= t.reviewsPullRequestCut,
               plan.actions.contains(where: { if case let .dispatch(ref) = $0 { ref.task == nil } else { false } }) {
                // The voice model phrases the offer from the skill's goals; no fixed line.
                if !plan.pieces.contains(where: { $0.content == .voice }) { plan.pieces.append(rules.voice()) }
                if plan.voiceBudget == .none { plan.voiceBudget = .short }
                plan.offer = Offer(asked: "", kind: .changeMap(pr.ref))
            }
            // Work start writes the which-task answer on the plan; only other plans are routed here.
            if plan.boardTask == nil,
               let routed = taskRoute(turn: turn, answers: answers, board: board, plan: plan, t: t) {
                if case .join = routed.route, looksAtTask(turn: turn, answers: answers, plan: plan, t: t) {
                    // A look, not an instruction: the view goes to the task's area and the task gains nothing.
                    plan.showTaskArea = routed.route
                    plan.taskRouteLine = routed.line + " (a look: the view moves to the task's area)"
                } else {
                    plan.boardTask = routed.route
                    plan.taskRouteLine = routed.line
                }
            }
            // Nothing is dispatched during the guide tour; the voice explains it instead.
            if board.guideTour, plan.actions.contains(where: { if case .guide = $0 { true } else { false } }) {
                return guideAnswerOnly(plan, sideEffects: board.guideHoldsSideEffects)
            }
            // During feature segments a new task goes out; the tour holds its result until the
            // segment ends.
            if board.guideTour, board.guideHoldsSideEffects,
               let released = guideReleasesWork(plan, answers: answers, t: t) {
                plan.guideReleasedWork = released
                return plan
            }
            if board.guideTour, let held = guideHeldWork(plan, sideEffects: board.guideHoldsSideEffects) {
                var answer = rules.voiceOnly(.short)
                answer.guideHeldWork = held
                answer.guideSpeaks = true
                return answer
            }
            // A reply over a paused walk ends on "Shall I continue with the walk?"; the walk never
            // resumes by itself.
            plan = rules.continueWalkOffer(plan)
            var walked = walkingShownLoop(plan, board: board)
            // A paused walk resumes on Jev's "continue" and starts over only on Jev's start over.
            if walked.skillSection?.walksLoop == true, let control = answers?.controlKind,
               control.confidence >= t.choiceConfidenceFloor {
                if control.value == .resume { walked.skillSection?.continues = true }
                if control.value == .startOver { walked.skillSection?.startsOver = true }
            }
            if let looked = rules.lookUpBeforeWalk(walked) { return looked }
            return closingOffer(walkGetsOneLine(walked), rules: rules)
        case let .event(event):
            return eventPlan(event, board: board, channels: channels)
        }
    }

    /// The plan's closing question when no rule set one: a finished walk starts again; a gist's first shown piece
    /// offers the pack's next layer when in view, else the view moves to it.
    static func closingOffer(_ plan: TurnPlan, rules: TurnRules) -> TurnPlan {
        let board = rules.board
        guard plan.offer == nil else { return plan }
        var plan = plan
        if plan.voiceBudget == .walk, let walk = plan.walk {
            let start = plan.actions.compactMap { action -> Address? in if case let .show(address) = action { address } else { nil } }.first
            if start.map({ !walk.steps.contains($0) }) ?? true { plan.offer = Offer(asked: Line.walkAgain, kind: .restartWalk(root: walk.root)) }
            return plan
        }
        let pieces = plan.pieces.filter { switch $0.content { case .island, .whiteboard: true; default: false } }
        let amended = plan.actions.compactMap { action -> Address? in if case let .amend(address) = action { address } else { nil } }.first
        guard plan.voiceBudget == .gistAndNudge, let address = pieces.first.flatMap({ $0.target ?? $0.reserved }) ?? amended
        else { return plan }
        let target = pieces.first.map(\.target) ?? amended
        let island = pieces.first.map { if case .island = $0.content { true } else { false } } ?? true
        let inView = target == nil || !island || target?.surface == board.islandInView
        plan.offer = inView ? rules.nextLayerOffer : Offer(asked: Line.lookAtIt, kind: .look(address))
        return plan
    }

    /// The held pack's first undrawn layer; `nil` when none is left.
    static func nextLayer(_ board: BoardState) -> PresentationSkill.Presentation.Offer? {
        guard let held = board.skillIsland, let skill = PresentationSkillRegistry.shared.skill(held.skill) else { return nil }
        return skill.presentation.layers.lazy.compactMap { id in skill.presentation.offers.first { $0.id == id } }
            .first { offer in
                guard let section = offer.section, TurnRules.runs(offer, on: board) else { return false }
                return held.anchors.contains(section) && !held.drawn.contains(section)
            }
    }

    /// A turn that plays a walk gets one setup line; the walk explains. A pack walk on the
    /// whiteboard keeps its gist budget.
    static func walkGetsOneLine(_ plan: TurnPlan) -> TurnPlan {
        var plan = plan
        let walksLoop = plan.skillSection?.walksLoop == true
        let cuts: [VoiceBudget] = walksLoop ? [.full, .gistAndNudge, .short, .walk]
            // An `answer-current-record` plan plays no walk, so it keeps its budget.
            : plan.packWalk != nil && plan.walk != nil ? [.full] : []
        guard cuts.contains(plan.voiceBudget) else { return plan }
        plan.planNotes.append("[canvas turn-plan] walk budget one_line was=\(plan.voiceBudget.traceName)"
                              + " walk=\(walksLoop ? "loop" : "pack")")
        plan.voiceBudget = .oneAcknowledgingLine
        return plan
    }

    /// Removes every route, dispatch and work-starting offer; with `sideEffects`, its amends too.
    static func guideAnswerOnly(_ plan: TurnPlan, sideEffects: Bool = false) -> TurnPlan {
        var plan = plan
        plan.boardTask = nil
        plan.showTaskArea = nil
        plan.taskRouteLine = nil
        plan.actions.removeAll {
            switch $0 {
            case .dispatch, .send, .reroute: true
            case .amend: sideEffects
            default: false
            }
        }
        if let offer = plan.offer {
            switch offer.kind {
            case .sendAgent, .askTask, .route, .lookUpInProject, .addToTaskOrNew: plan.offer = nil
            default: break
            }
        }
        return plan
    }

    /// One new, dispatched task that Jev reads as `needs_work` and `task_specified`; anything else is held (`nil`).
    static func guideReleasesWork(_ plan: TurnPlan, answers: JevAnswers?, t: Thresholds) -> String? {
        guard plan.documentWrite == nil, plan.boardTask == nil, plan.offer == nil,
              case let .work(ref) = plan.intent, ref.task == nil,
              (answers?.needsWork ?? 0) >= t.needsWork, (answers?.taskSpecified ?? 0) >= t.taskSpecified else {
            return nil
        }
        var dispatches = false
        for action in plan.actions {
            switch action {
            case let .dispatch(target):
                guard target.task == nil else { return nil }
                dispatches = true
            case .send, .reroute, .amend, .openBrowserTab, .serve, .changeMap(.openFile):
                return nil
            default:
                continue
            }
        }
        return dispatches ? plan.intent.traceName : nil
    }

    /// `nil` when the plan starts or sends nothing; with `sideEffects`, document, browser, server, file and island writes count too.
    static func guideHeldWork(_ plan: TurnPlan, sideEffects: Bool = false) -> String? {
        if sideEffects, let write = plan.documentWrite { return write }
        switch plan.intent {
        case .work, .sendDocument, .workflow, .splitBrief, .showBrief:
            return plan.intent.traceName
        case let .createDocument(kind) where kind == DocumentKind.brief.id:
            return plan.intent.traceName
        case .createDocument, .focusDocument, .openBrowser, .serve:
            if sideEffects { return plan.intent.traceName }
        default:
            break
        }
        for action in plan.actions {
            switch action {
            case .dispatch, .send, .reroute: return action.traceName
            case .openBrowserTab, .serve, .changeMap(.openFile):
                if sideEffects { return action.traceName }
            default: continue
            }
        }
        if let offer = plan.offer {
            switch offer.kind {
            case .sendAgent, .askTask, .route, .lookUpInProject, .addToTaskOrNew:
                return "offer:" + offer.kind.traceName
            default:
                break
            }
        }
        if plan.boardTask != nil { return "board_task" }
        return nil
    }

    /// A typed turn is always addressed to Canvas: Jev's `noise` is read as respond at the same confidence.
    static func typedNeverNoise(_ turn: Turn, _ answers: JevAnswers?) -> JevAnswers? {
        guard turn.typed, var answers, let kind = answers.turnKind, kind.value == .noise else { return answers }
        answers.turnKind = JevAnswers.Choice(.respond, confidence: kind.confidence)
        return answers
    }

    public static func typedNoiseLine(_ turn: Turn, _ answers: JevAnswers?) -> String? {
        guard turn.typed, let kind = answers?.turnKind, kind.value == .noise else { return nil }
        let p = (kind.confidence * 100).rounded() / 100
        return "typed turn: jev read turn_kind=noise@\(p); planned as respond (a typed turn is never noise)"
    }

    /// A look turn whose plan moves the view nowhere looks at the named task. With `which_action` answered, Jev's look actions at the choice floor replace the look words.
    static func looksAtTask(turn: Turn, answers: JevAnswers? = nil, plan: TurnPlan, t: Thresholds) -> Bool {
        guard asksToLook(turn, answers: answers, t: t), !asksForNew(answers, t: t), plan.intent == .answer else {
            return false
        }
        return !plan.actions.contains {
            switch $0 {
            case .show, .present, .openIsland, .draw, .dispatch, .send: true
            default: false
            }
        }
    }

    static func asksToLook(_ turn: Turn, answers: JevAnswers?, t: Thresholds) -> Bool {
        let key = JevAnswers.Key.whichAction.rawValue
        guard turn.source != .click, let answers,
              let shares = answers.probabilities[key].flatMap({ $0.isEmpty ? nil : $0 })
                ?? answers.whichAction.map({ [$0.value: $0.confidence] }) else {
            return asksToLook(turn.text)
        }
        let look = ActionCatalogue.lookKeys.reduce(0) { sum, option in
            sum + shares.filter { ActionCatalogue.normalised($0.key) == option }.values.reduce(0, +)
        }
        return look >= t.choiceConfidenceFloor
    }

    /// A merged continuation never asks the held question again: the earlier ask stays held and the voice stays quiet.
    static func notAskedAgain(_ plan: TurnPlan, board: BoardState) -> TurnPlan {
        func question(_ kind: OfferKind) -> Substring { kind.traceName.prefix { $0 != ":" } }
        guard board.mergedRequest != nil, plan.actions.isEmpty, let held = board.pendingOffer, let offer = plan.offer,
              question(offer.kind) == question(held.kind) else { return plan }
        var quiet = plan
        quiet.offer = nil
        quiet.pieces.removeAll { if case .line = $0.content { true } else { $0.content == .voice } }
        quiet.voiceBudget = .none
        quiet.planNotes.append("[canvas level] offer=\(question(held.kind)) held;"
                               + " not asked again on a merged continuation")
        return quiet
    }

    /// A plan that sends work: the which-task level routes it to a task.
    static func sendsWork(_ plan: TurnPlan) -> Bool {
        if case .work = plan.intent { return true }
        return plan.actions.contains {
            switch $0 {
            case .dispatch, .send: true
            default: false
            }
        }
    }

    /// The route of a plan work start did not route. `nil` for non-instructions and for a turn Bicycle could
    /// not understand.
    static func taskRoute(turn: Turn, answers: JevAnswers?, board: BoardState, plan: TurnPlan,
                          t: Thresholds) -> (route: BoardTaskRoute, line: String)? {
        switch plan.intent {
        case .noise, .control, .show, .present, .restorePresentation, .serve, .undo, .endFocus:
            return nil
        default:
            break
        }
        if plan.voiceBudget.clarifies || plan.pieces.contains(where: {
            if case let .line(text) = $0.content { Line.isRepeatRequest(text) } else { false }
        }) { return nil }
        let words = plan.taskInstruction ?? [board.mergedRequest, turn.text].compactMap { $0 }.joined(separator: " ")
        return whichTask(turn: turn, answers: answers, board: board, isWork: sendsWork(plan), words: words, t: t)
            .map { (route: $0.route, line: $0.line) }
    }

    /// The which-task level. A task the person points at is the answer unless `which_task` names another
    /// task at `whichTaskCut`. Else reads `which_task` by its top choice; `low` is a top-choice join under
    /// `whichTaskCut`. Work read `none` joins its best task within `whichTaskRunnerUpGap`, else opens a new one.
    static func whichTask(turn: Turn, answers: JevAnswers?, board: BoardState, isWork: Bool, words: String,
                          t: Thresholds) -> (route: BoardTaskRoute, line: String, low: Bool)? {
        if let pointed = pointedBoardTask(turn: turn, board: board) {
            let named = answers?.whichTask.flatMap { choice in
                board.boardTasks.first { taskKey($0.optionKey) == taskKey(choice.value) }.map { ($0, choice.confidence) }
            }
            let overruled = named.map { $0.0.id != pointed.id && $0.1 >= t.whichTaskCut } ?? false
            if !overruled {
                let which = answers?.whichTask.map { "\($0.value)@\(($0.confidence * 100).rounded() / 100)" }
                let line = "task route pointed which=\(which ?? "unanswered") → join"
                    + " task=\(BoardTaskStore.traceID(pointed.id)) label=\(pointed.label)"
                return (.join(id: pointed.id, label: pointed.label), line, false)
            }
        }
        // Work with no `which_task` answer still belongs to a task: it reads as `none`, so it opens a new one.
        let unanswered: JevAnswers.Choice<String>? = isWork ? JevAnswers.Choice(JevAnswers.noneKey, confidence: 0) : nil
        guard let choice = answers?.whichTask ?? unanswered else { return nil }
        // Jev may answer `bt-…` as `bt_…`; both sides are compared in one form.
        let value = taskKey(choice.value)
        let task = board.boardTasks.first { taskKey($0.optionKey) == value }
        let low = choice.confidence < t.whichTaskCut
        var note = ""
        var route: BoardTaskRoute
        if let task {
            route = .join(id: task.id, label: task.label)
            if low { note = " (low, below \(t.whichTaskCut))" }
        } else if value == taskKey(JevAnswers.noneKey) {
            route = .none
            if isWork, let (runnerUp, gap) = runnerUpTask(answers: answers, top: choice, board: board),
               gap <= whichTaskRunnerUpGap {
                route = .join(id: runnerUp.id, label: runnerUp.label)
                note = " (work; second choice within \((gap * 100).rounded() / 100) of none)"
            } else if isWork {
                // Every instruction that sends work belongs to a task; `none` is for plain answers only.
                route = .new(id: turn.id, label: BoardTask.provisionalLabel(from: words))
                note = " (work; none read as new)"
            }
        } else {
            route = isWork ? .new(id: turn.id, label: BoardTask.provisionalLabel(from: words)) : .none
            if value != taskKey(JevAnswers.newTaskKey) { note = " (no task has this key)" }
        }
        // A correction right after an instruction joins its task rather than opening a second one.
        var joinedCorrection = false
        if case .new = route, let previous = correctedTask(turn: turn, board: board) {
            route = .join(id: previous.id, label: previous.label)
            joinedCorrection = true
        }
        let lowJoin = task != nil && low
        let p = (choice.confidence * 100).rounded() / 100
        let line = "task route which=\(choice.value) p=\(p) → \(route.traceName)"
            + " task=\(route.taskID.map(BoardTaskStore.traceID) ?? "none") label=\(route.label ?? "none")"
            + note
            + (joinedCorrection ? " (a correction of the task's latest instruction)" : "")
        return (route, line, lowJoin)
    }

    /// The task whose island the person selected or anchored: one of its islands, or its running agent's.
    static func pointedBoardTask(turn: Turn, board: BoardState) -> BoardTask? {
        let surfaces = Set(turn.anchors.map(\.surface))
        guard !surfaces.isEmpty else { return nil }
        return board.boardTasks.first { task in
            task.islandIDs.contains(where: surfaces.contains) || board.openTasks.contains { agent in
                agent.taskLabel == task.label && agent.anchors.contains { surfaces.contains($0.surface) }
            }
        }
    }

    /// A work turn whose `which_task` top choice is `none` joins its best
    /// task when that task's probability is within this of `none`'s.
    static let whichTaskRunnerUpGap: Double = 0.15

    /// `nil` when Jev sent no probabilities or no task is among them.
    static func runnerUpTask(answers: JevAnswers?, top: JevAnswers.Choice<String>,
                             board: BoardState) -> (BoardTask, Double)? {
        guard let scores = answers?.probabilities[JevAnswers.Key.whichTask.rawValue], !scores.isEmpty else {
            return nil
        }
        let topP = scores.first { taskKey($0.key) == taskKey(top.value) }?.value ?? top.confidence
        let best = scores.compactMap { key, p -> (BoardTask, Double)? in
            guard let task = board.boardTasks.first(where: { taskKey($0.optionKey) == taskKey(key) }) else {
                return nil
            }
            return (task, p)
        }.max { $0.1 < $1.1 }
        guard let best else { return nil }
        return (best.0, max(0, topP - best.1))
    }

    static let correctionWindow: TimeInterval = 60

    /// The newest open task within `correctionWindow` when the turn corrects, continues or answers "What should the agent do?" about its instruction.
    static func correctedTask(turn: Turn, board: BoardState) -> BoardTask? {
        var answersAskTask = false
        if case .askTask = board.pendingOffer?.kind { answersAskTask = true }
        guard board.mergedRequest != nil || answersAskTask || BoardTask.isCorrection(turn.text) else { return nil }
        return board.boardTasks
            .filter { $0.state == .open && $0.id != turn.id
                && turn.at.timeIntervalSince($0.createdAt) < correctionWindow }
            .max { $0.createdAt < $1.createdAt }
    }

    /// A `which_task` key in one form: lower case, hyphens and spaces as
    /// underscores.
    static func taskKey(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
    }
}
