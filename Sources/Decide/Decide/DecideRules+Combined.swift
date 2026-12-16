import Foundation
import Base
import VoiceTurn

// Related Jev answers combine by noisy-OR (missing = 0); each score acts at its act cut and asks
// from its ask cut. Read only on a turn the other rules left to the default.

extension Decide {

    /// A missing answer counts as 0.
    static func noisyOr(_ probabilities: [Double?]) -> Double {
        1 - probabilities.reduce(1) { $0 * (1 - Swift.min(Swift.max($1 ?? 0, 0), 1)) }
    }

    struct Combined {
        enum Band: String { case act, ask, none }

        let score: CombinedScore
        let inputs: [(name: String, p: Double?)]
        let act: Double
        let ask: Double

        init(_ score: CombinedScore, _ inputs: [(name: String, p: Double?)], t: Thresholds) {
            self.score = score
            self.inputs = inputs
            let cuts = t.cuts(score)
            act = cuts.act
            ask = cuts.ask
        }

        var value: Double { Decide.noisyOr(inputs.map(\.p)) }

        var band: Band { value >= act ? .act : value >= ask ? .ask : .none }

        /// The first one on a tie; `nil` when none is above 0.
        var strongest: String? {
            var best: (name: String, p: Double)?
            for input in inputs {
                let p = input.p ?? 0
                if p > (best?.p ?? 0) { best = (input.name, p) }
            }
            return best?.name
        }

        var traceLine: String {
            func f(_ x: Double) -> String { String(format: "%.2f", x) }
            let listed = inputs.map { "\($0.name)=\($0.p.map(f) ?? "unanswered")" }.joined(separator: ",")
            return "combined \(score.rawValue) score=\(f(value)) inputs=\(listed) act=\(f(act)) ask=\(f(ask))"
                + " → \(band.rawValue)"
        }
    }
}

extension Decide.TurnRules {

    // MARK: Reading the inputs

    /// Its share in the distribution, else the top choice's confidence when it is `option`, else 0.
    func probability(_ key: JevAnswers.Key, _ option: String, top: (value: String, confidence: Double)?) -> Double? {
        if let shares = answers?.probabilities[key.rawValue], !shares.isEmpty { return shares[option] ?? 0 }
        guard let top else { return nil }
        return top.value == option ? top.confidence : 0
    }

    var namedPlaceTop: (value: String, confidence: Double)? {
        answers?.namedPlace.map { ($0.value.rawValue, $0.confidence) }
    }

    /// `named_place` lists `new_island` and each island; the island share is their sum.
    var namedIslandShare: Double? {
        let skipped: Set<String> = [JevAnswers.NamedPlace.none.rawValue, JevAnswers.NamedPlace.whiteboard.rawValue]
        if let shares = answers?.probabilities[JevAnswers.Key.namedPlace.rawValue], !shares.isEmpty {
            return shares.filter { !skipped.contains($0.key) }.values.reduce(0, +)
        }
        guard let top = namedPlaceTop else { return nil }
        return top.value == JevAnswers.NamedPlace.island.rawValue ? top.confidence : 0
    }

    /// named_place whiteboard, named_format diagram, collaborate_on_board.
    var visualScore: Decide.Combined {
        let format = answers?.namedFormat.map { ($0.value.rawValue, $0.confidence) }
        return Decide.Combined(.visual, [
            ("whiteboard", probability(.namedPlace, JevAnswers.NamedPlace.whiteboard.rawValue, top: namedPlaceTop)),
            ("diagram", probability(.namedFormat, JevAnswers.NamedFormat.diagram.rawValue, top: format)),
            ("collaborate", answers?.collaborateOnBoard),
        ], t: t)
    }

    /// named_place island, and answer_size 1–5 mapped to 0–1 as `(size − 1) / 4`.
    var islandScore: Decide.Combined {
        let size = answers?.answerSize.map { Swift.min(Swift.max(($0.level - 1) / 4, 0), 1) }
        return Decide.Combined(.islandOrSpoken, [
            ("island", namedIslandShare),
            ("answer_size", size),
        ], t: t)
    }

    // MARK: Respond: visual, island or spoken, about this project

    /// The island score's ask band speaks the answer without asking: no offer to put a spoken answer on an island exists yet.
    func combinedDefault(_ gate: CoverageGate?, source answerSource: AnswerSourceRead?) -> Decide.TurnPlan {
        // A click or a pure acknowledgement is answered by the voice; nothing is asked.
        guard turn.source != .click, !onlyAcknowledges else { return voiceOnly() }
        let large = answers?.answerSize.map(t.isLargeAnswer) ?? false
        let visual = visualScore
        let island = islandScore
        let project = projectRead(gate, source: answerSource)
        var made: Decide.TurnPlan
        // With the action layer's answer chosen, `which_action` picks the form, not the combined scores.
        let ranked = answerForm != nil
        var form = "answer_now"
        if answerForm == "draw" {
            if visual.band != .act, choice(answers?.answerShape) == .process {
                made = process()
            } else {
                made = drawn(by: visual.strongest, large: large)
            }
            form = "draw"
        } else if answerForm == "island_answer" {
            made = self.island(amend: nil)
            form = "island_answer"
        } else if !ranked, visual.band == .act {
            made = drawn(by: visual.strongest, large: large)
            form = "draw"
        } else if !ranked, island.band == .act {
            made = self.island(amend: nil)
            form = "island_answer"
        } else if !ranked, visual.band == .ask {
            made = drawAsk()
            form = "draw_ask"
        } else {
            // A reply that would only speak reads `on_data_structure` against the ask-to-draw bands.
            made = askToDraw(voiceOnly())
        }
        made.combinedDecisions = [project, visual, island].compactMap { $0 }.map(\.traceLine)
        made.planNotes.append("[canvas answer] form=\(form) by=combined" + (ranked ? " ranked=\(answerForm ?? "")" : ""))
        return made
    }

    func drawAsk() -> Decide.TurnPlan {
        let asked = Decide.Line.drawOnWhiteboard
        return said(asked, offer: Decide.Offer(asked: asked, kind: .drawOnWhiteboard(
            request: turn.text, together: visualScore.strongest == "collaborate")))
    }

    /// A diagram goes on an island when the answer is large, else on the whiteboard.
    func drawn(by strongest: String?, large: Bool) -> Decide.TurnPlan {
        switch strongest {
        case "collaborate":
            return whiteboard(target: nil, together: true)
        case "diagram" where large:
            var made = island(amend: nil)
            made.authorFormat = .diagram
            return made
        default:
            return whiteboard(target: nil)
        }
    }

    /// The island stays where the rules put it; its author is told to draw a diagram.
    func withCombinedDiagram(_ plan: Decide.TurnPlan) -> Decide.TurnPlan {
        guard plan.combinedDecisions.isEmpty, plan.explanation == nil, turn.source != .click,
              answers?.answerSize.map(t.isLargeAnswer) == true,
              plan.pieces.contains(where: { if case .island = $0.content { true } else { false } }) else { return plan }
        let visual = visualScore
        guard visual.band == .act, visual.strongest == "diagram" else { return plan }
        var made = plan
        made.authorFormat = .diagram
        made.combinedDecisions = [visual.traceLine]
        return made
    }

    /// Read only where `answer_source` did not decide and neither answer reached its own cut.
    func projectRead(_ gate: CoverageGate?, source answerSource: AnswerSourceRead?) -> Decide.Combined? {
        guard answerSource == nil, let gate, gate.aboutProject == nil else { return nil }
        return Decide.Combined(.aboutProject, [
            ("needs_board_memory", answers?.needsBoardMemory),
            ("subject_on_board", answers?.subjectOnBoard),
        ], t: t)
    }

    // MARK: Walk

    func walkOrExplainFresh() -> Decide.TurnPlan {
        if let walked = drawingWalkOrExplainFresh() { return walked }
        // One owner for which island (J4): the place layer picks it; `walk_subject` is not read for it.
        guard turn.source != .click else { return explainFresh() }
        let ranking = placeRanking
        if case .collision = ranking.outcome, let asked = askWhichIslandToWalk(ranking) { return asked }
        guard let surface = ranking.taken?.surface,
              let place = board.places.first(where: { $0.kind == .island && $0.address.surface == surface }),
              let walk = islandWalk(over: surface) else { return explainFresh() }
        let share = ranking.rescaled.first { $0.place == .island(surface) }?.value ?? 0
        let score = Decide.Combined(.walkIsland, [
            ("place", share),
            ("subject_on_board", answers?.subjectOnBoard),
        ], t: t)
        var made: Decide.TurnPlan
        if score.band != .none, let asked = askWhichIslandToWalk(ranking, top: place) {
            made = asked
        } else {
            switch score.band {
            case .act:
                made = narrated(walk, startOver: false)
            case .ask:
                // The voice words it from the goal; the fixed line is the offer's record.
                let asked = Decide.Line.walkOrFresh(place.label)
                made = said(asked, offer: Decide.Offer(asked: asked, kind: .walkOrFresh(root: walk.root,
                                                                                       request: turn.text)))
                made.pieces = [voice()]
                made.voiceBudget = .short
                made.voiceTask = "Do not walk or explain anything yet. The person asked: \"\(heardWords)\". One "
                    + "island on the board may be what they mean; its title is \"\(place.label)\". Ask one short "
                    + "question, in your own words, whether to walk through that one or explain it fresh. Name it "
                    + "by its subject in two to four plain words, not by its full title, and do not say the word "
                    + "\"island\". Say nothing before the question. Then stop and wait for the answer."
            case .none:
                made = explainFresh()
            }
        }
        made.combinedDecisions.append(score.traceLine)
        return made
    }

    /// Asks which island when two collide in the place layer, or Jev's skill pick names another skill than the walked island's. `nil`: the walk score decides.
    func askWhichIslandToWalk(_ ranking: Decide.PlaceRanking, top place: Decide.BoardState.Place? = nil)
        -> Decide.TurnPlan? {
        let walkable = { (surface: SurfaceID) in self.islandWalk(over: surface) != nil }
        let registry = PresentationSkillRegistry.shared
        let topSurface = place?.address.surface ?? ranking.rescaled.first?.place.surface
        let topSkill = topSurface.flatMap { registry.islandSkill($0) }.map(PresentationSkill.normalisedID)
        let turnSkill = skillPick
        let otherSkill = turnSkill != nil && topSkill != nil && topSkill != turnSkill
        let line = "[canvas island-plan] route=ask_island top=\(topSurface ?? "none")"
            + " top_skill=\(topSkill ?? "none") turn_skill=\(turnSkill ?? "none") | "
            + ranking.traceLine(group: "walk")
        if case let .collision(first, second) = ranking.outcome,
           let a = first.surface, let b = second.surface, walkable(a), walkable(b) {
            var made = askWhichIsland(a, b, request: heardWords, again: false)
            made.planNotes.append(line + " near=yes other_skill=\(otherSkill ? "yes" : "no") outcome=ask")
            return made
        }
        if otherSkill, let topSurface, let runner = ranking.rescaled.compactMap(\.place.surface)
            .first(where: { $0 != topSurface && walkable($0) }) {
            var made = askWhichIsland(topSurface, runner, request: heardWords, again: false)
            made.planNotes.append(line + " near=no other_skill=yes outcome=ask")
            return made
        }
        Trace.line(line + " outcome=no_ask")
        return nil
    }

    static func islandOptions(_ first: SurfaceID, _ second: SurfaceID, board: Decide.BoardState)
        -> [JevAnswers.Option] {
        [first, second].map { surface in
            if surface == JevAnswers.newIslandKey { return JevAnswers.Option(key: surface, label: "A new island") }
            let label = board.places.first { $0.kind == .island && $0.address.surface == surface }?.label
            return JevAnswers.Option(key: surface, label: label ?? surface)
        }
    }

    func askWhichIsland(_ first: SurfaceID, _ second: SurfaceID, request: String, again: Bool,
                        forAnswer: Bool = false) -> Decide.TurnPlan {
        let options = Self.islandOptions(first, second, board: board)
        let titles = options.map { "\"" + $0.label + "\"" }.joined(separator: " and ")
        var made = plan(.answer, pieces: [voice()], budget: .short,
                        offer: Decide.Offer(asked: "Which one: " + options.map(\.label).joined(separator: "; ") + "?",
                                            kind: .chooseIsland(first: first, second: second, request: request,
                                                                forAnswer: forAnswer),
                                            choices: options))
        let what = forAnswer ? "Do not answer yet. The person asked: \"\(request)\". The answer could go in two "
            + "places on the board. Their titles are \(titles). Ask"
            : "Do not walk anything yet. The person asked: \"\(request)\". Two pictures on the board could be the "
            + "one they mean. Their titles are \(titles). Ask"
        made.voiceTask = (again ? "The person's last reply did not pick one of the two. " : "")
            + what + " one short question, in your own words, that names each "
            + "one by its subject in two to four plain words, not by its full title, and that does not say the "
            + "word \"island\". Name no other choice. Say nothing before the question. Then stop and wait for the "
            + "answer."
        return made
    }

    /// A reply naming neither island but replying to the offer is asked again.
    func chosenIslandReply() -> Decide.TurnPlan? {
        guard turn.source != .click,
              case let .chooseIsland(first, second, request, forAnswer)? = board.pendingOffer?.kind,
              let answers else { return nil }
        let key = answers.offerChoice?.value
        let probability = jevProbability(.offerChoice, answers.offerChoice)
        let floor = Decide.agentRunRecommendationFloor
        let shares = answers.probabilities[JevAnswers.Key.offerChoice.rawValue] ?? [:]
        let read = [first, second].map { "\($0)=\(Self.p(shares[$0]))" }.joined(separator: ",")
        func line(_ outcome: String) -> String {
            "[canvas rank] layer=L2 group=choose_island offer=choose_island:\(first)/\(second)"
                + " offer_choice=\(key ?? "unanswered")@\(Self.p(probability)) options=\(read) cut=\(floor)"
                + " accepts_pending_offer=\(Self.p(answers.acceptsPendingOffer)) cut=\(t.acceptsPendingOffer)"
                + " outcome=\(outcome)"
        }
        if let key, (probability ?? 0) >= floor, key == first || key == second,
           let made = chosenIsland(key, request: request, forAnswer: forAnswer) {
            return noted(made, line("take:\(key)"))
        }
        guard repliesToOffer else {
            Trace.line(line("other-turn"))
            return nil
        }
        return noted(askWhichIsland(first, second, request: request, again: true, forAnswer: forAnswer),
                     line("ask-again"))
    }

    /// The chosen island gets the answer or is walked. A press and a reply in words both land here.
    func chosenIsland(_ key: SurfaceID, request: String, forAnswer: Bool) -> Decide.TurnPlan? {
        if forAnswer {
            var rules = self
            rules.turn.text = request
            return answering(.accept, rules.island(amend: Address(surface: key)))
        }
        return islandWalk(over: key).map { answering(.accept, narrated($0, startOver: false)) }
    }

    /// Read before deciding a turn asks for a new drawing (`asksForNewDrawing`).
    var drawingWalkScore: Decide.Combined? {
        guard let subject = answers?.walkSubject, subject.value != JevAnswers.notOnBoardKey else { return nil }
        return Decide.Combined(.walkIsland, [
            ("walk_subject", subject.confidence),
            ("subject_on_board", answers?.subjectOnBoard),
        ], t: t)
    }

    /// From the ask cut a named drawing is walked too, since a fresh explanation would draw it
    /// again.
    func drawingWalkOrExplainFresh() -> Decide.TurnPlan? {
        guard turn.source != .click, let score = drawingWalkScore, score.band != .none, !asksForNewDrawing,
              let subject = answers?.walkSubject,
              let drawing = drawingNamed(board.place(key: subject.value)?.address),
              var made = walkDrawing(drawing) else { return nil }
        made.combinedDecisions.append(score.traceLine)
        return made
    }

    // MARK: The answers to the asks

    func acceptCombined(_ offer: Decide.Offer) -> Decide.TurnPlan? {
        var made: Decide.TurnPlan
        switch offer.kind {
        case let .drawOnWhiteboard(request, together):
            made = held(request) { $0.whiteboard(target: nil, together: together) }
        case let .drawOnBoard(subject):
            let walk = held(subject) { $0.askDrawWalk() ?? $0.voiceOnly() }
            guard !Self.isVoiceOnly(walk) else { return nil }
            made = walk
            made.planNotes.append("[canvas island-plan] route=ask_draw outcome=accepted"
                                  + " subject=\"\(subject.prefix(60))\"")
        case let .lookUpInProject(question):
            // A yes to an offer, so the app never reads the "yes" as a yes to a running task.
            return plan(.offerReply(.accept), pieces: [line(Decide.Line.lookingItUp)], budget: .answerAndCheck,
                        actions: [.dispatch(Decide.TaskRef(task: nil, action: .new, brief: question))])
        case let .walkOrFresh(root, _):
            guard let walk = islandWalk(over: root.surface) else { return nil }
            made = narrated(walk, startOver: false)
        case let .walkFlowchart(root):
            // The reserved address is not on the board once the island is minted: prefer the minted address, else the island in view.
            let onBoard = board.places.contains { $0.address.surface == root.surface }
            guard let surface = onBoard ? root.surface : board.islandInView ?? board.subjectIsland,
                  let walk = islandWalk(over: surface) else { return nil }
            made = narrated(walk, startOver: true)
        case let .changeMap(pr):
            guard var made = mapPlan(pr) else { return nil }
            made.intent = .offerReply(.accept)
            return made
        case let .waysDeeper(_, options, pr):
            // A yes with no pick takes the pack's next layer, or the voice asks which.
            if let key = choice(answers?.offerChoice), options.contains(where: { $0.key == key }) {
                guard var made = wayDeeper(key, pr: pr) else { return nil }
                made.intent = .offerReply(.accept)
                return made
            }
            guard var made = nextLayerPlan() else { return nil }
            made.intent = .offerReply(.accept)
            return made
        case let .diveIntoPullRequest(pr):
            let words = PresentationSkillRegistry.shared.skill(presenting: pr)?.presentation
                .prompt("overview_question", filling: pr.promptValues) ?? pr.url
            made = held(words) { rules in
                rules.codeChangePlan() ?? rules.island(amend: nil)
            }
        case let .addToTaskOrNew(task, request):
            // The agent finished while Canvas asked: the words start a new one.
            guard board.openTasks.contains(where: { $0.id == task }) else { return newAgent(request) }
            let ref = Decide.TaskRef(task: task, action: .refine, brief: request)
            return plan(.work(ref), pieces: [], budget: .none, actions: [.send(ref)])
        case let .stopTask(task):
            // To "Which agent should I stop?" the yes must name one.
            guard let id = task ?? namedOpenTask?.id ?? pointedTask else { return nil }
            guard board.openTasks.contains(where: { $0.id == id }) else {
                return said(Decide.Line.stopTaskGone, intent: .offerReply(.accept))
            }
            return stopped(id)
        case let .openInBrowser(request):
            // Keeps the open-browser intent, which offers the voice the tab tool to write the URL.
            return held(request) { $0.openBrowser() }
        case let .operateOnWebsite(brief, tab):
            return said(Decide.Line.offerAccepted, intent: .offerReply(.accept), actions: [.dispatch(newRequest(brief: brief))])
        default:
            return nil
        }
        made.intent = .offerReply(.accept)
        return made
    }

    func declineCombined(_ offer: Decide.Offer) -> Decide.TurnPlan? {
        switch offer.kind {
        case let .drawOnBoard(subject):
            // The board keeps the decline, so Bicycle asks at most once on this subject.
            var made = declined()
            made.drawDecline = .record(subject)
            made.planNotes.append("[canvas island-plan] route=ask_draw outcome=declined"
                                  + " subject=\"\(subject.prefix(60))\"")
            return made
        case let .walkOrFresh(_, request):
            var made = held(request) { $0.explainFresh() }
            made.intent = .offerReply(.decline)
            return made
        case let .addToTaskOrNew(_, request):
            return newAgent(request)
        case .continueWalk:
            // The paused walk ends when the plan is staged (`LoopNarrator.answerStaged`).
            return declined()
        case let .sendLoopBrief(pack, _):
            return loopSendOfferDeclined(pack)
        default:
            return nil
        }
    }

    /// A yes to an offer, so the app never reads "no" or "a new one" as a yes to the running task.
    func newAgent(_ request: String) -> Decide.TurnPlan {
        said(Decide.Line.offerAccepted, intent: .offerReply(.accept),
             actions: [.dispatch(newRequest(brief: request))])
    }

    /// Jev's answers to the reply are not read; the voice keeps this turn's grounding.
    func held(_ request: String, _ build: (Decide.TurnRules) -> Decide.TurnPlan) -> Decide.TurnPlan {
        var asked = turn
        asked.text = request
        let rules = Decide.TurnRules(turn: asked, answers: nil, board: board, t: t, channels: channels,
                                     source: source, version: version, previous: previous)
        var made = build(rules)
        made.grounding = grounding
        made.specificUncovered = specificUncovered
        made.pieces = made.pieces.map { $0.content == .voice ? voice() : $0 }
        return made
    }
}
