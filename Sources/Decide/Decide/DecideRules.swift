import Foundation
import Base
import KnowledgeBase
import VoiceTurn

// The rules of `Decide.plan`: app-owned checks, then fixed layers L1 and L2, then the action layer ranked by Jev's `which_action`. No I/O.

extension Decide {

    /// `request_intelligible` from here up to the understood cut is partly understood: the voice asks its best guess back.
    public static let guessMeaningFloor = 0.3

    /// The words, lowercased, letters only, padded with spaces so a phrase
    /// matches on word boundaries.
    static func spaced(_ text: String) -> String {
        " " + text.lowercased().map { $0.isLetter || $0 == "'" ? $0 : " " }.map(String.init).joined()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ") + " "
    }

    /// Words that ask to look at something already there. A look never writes.
    static func asksToLook(_ text: String) -> Bool {
        let words = spaced(text)
        let showsAnswer = [" show me how ", " show me why ", " show me what ", " show me a ", " show me an "]
            .contains { words.contains($0) }
        if !showsAnswer, words.contains(" show me ") { return true }
        return [" go back to ", " move back to ", " take me to ", " focus on ",
                " put focus ", " put that focus ", " bring up ", " scroll to "]
            .contains { words.contains($0) }
    }

    /// No word lists patch Jev; Jev reads the turn as asking for something not yet on the board.
    static func asksForNew(_ answers: JevAnswers?, t: Thresholds) -> Bool {
        guard let answers else { return false }
        func top<Value>(_ answer: JevAnswers.Choice<Value>?) -> Value? {
            answer.flatMap { $0.confidence >= t.choiceConfidenceFloor ? $0.value : nil }
        }
        return top(answers.target) == JevAnswers.newIslandKey || top(answers.thingOnBoard) == JevAnswers.noneKey
            || top(answers.namedPlace) == .whiteboard
    }

    static func refersBack(_ text: String) -> Bool {
        let words = spaced(text)
        return [" it ", " this ", " that ", " them ", " these ", " those "].contains { words.contains($0) }
    }

    /// A bare acknowledgement or yes/no with nothing else in it. English-only fallback when Jev did not answer.
    static func isBareReply(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        guard !words.isEmpty, words.count <= 6 else { return false }
        return words.allSatisfy { bareReplyWords.contains($0) } && words.contains { bareReplyCores.contains($0) }
    }

    static let bareReplyCores: Set<String> = [
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "alright", "fine", "great", "thanks", "thank",
        "cool", "nice", "perfect", "awesome", "gotcha", "works", "no", "nope", "nah", "right",
    ]
    static let bareReplyWords: Set<String> = bareReplyCores.union([
        "that", "that's", "s", "it", "sounds", "good", "you", "so", "much", "all", "got", "makes", "sense",
        "i", "see", "oh", "ah", "um", "uh", "hmm", "mm", "then", "for", "now", "not", "just", "maybe", "later",
    ])

    struct TurnRules {
        var turn: Turn
        let answers: JevAnswers?
        let board: BoardState
        let t: Thresholds
        let channels: ChannelRegistry
        let source: PlanSource
        let version: Int
        let previous: TurnPlan?
        /// The answer action the action layer chose; `nil` when another builder calls the respond rules.
        var answerForm: String?

        var person: Patch.Actor { turn.by }
        var voiceChannel: ChannelID { channels.best(for: [])?.id ?? StandardChannel.voice.id }

        /// On a respond turn about this project, partial coverage with `answer_in_context` below
        /// its cut does not ground.
        var grounding: Grounding {
            switch answers?.contextCoverage?.value {
            case .complete, .partial: coverageGate?.fallsShort == true ? .uncovered : .covered
            case .insufficient, nil: .uncovered
            }
        }

        // MARK: Building plans

        func plan(_ intent: Intent, pieces: [Piece], placement: Placement = .none, budget: VoiceBudget,
                  offer: Offer? = nil, actions: [Action] = [], walk: Walk? = nil) -> TurnPlan {
            var made = TurnPlan(intent: intent, pieces: pieces, placement: placement, voiceBudget: budget,
                                offer: offer, actions: actions, walk: walk, grounding: grounding, source: source,
                                version: version, actor: person)
            made.specificUncovered = specificUncovered
            return made
        }

        /// Uncovered and `answer_source` says not general knowledge. Not on a code-change turn with a pasted PR: its material is the context.
        var specificUncovered: Bool {
            guard grounding == .uncovered, let source = choice(answers?.answerSource), source != .model
            else { return false }
            if board.pullRequest?.source == .paste, codeChangeSkill { return false }
            return answers?.answerInContext.map { $0 < t.answerInContextCut } ?? true
        }

        /// Uncovered, it points at a finished agent answer when the board has one.
        func voice(about target: Address? = nil) -> Piece {
            Piece(id: "voice", channel: voiceChannel, content: .voice,
                  target: target ?? (grounding == .uncovered ? board.finishedAnswer : nil))
        }

        func line(_ text: String) -> Piece {
            Piece(id: "voice", channel: voiceChannel, content: .line(text))
        }

        func said(_ text: String, intent: Intent = .answer, offer: Offer? = nil,
                  actions: [Action] = []) -> TurnPlan {
            plan(intent, pieces: [line(text)], budget: .none, offer: offer, actions: actions)
        }

        func voiceOnly(_ budget: VoiceBudget = .full) -> TurnPlan {
            plan(.answer, pieces: [voice()], budget: budget)
        }

        // MARK: Reading answers

        func choice<Value>(_ answer: JevAnswers.Choice<Value>?) -> Value? {
            guard let answer, answer.confidence >= t.choiceConfidenceFloor else { return nil }
            return answer.value
        }

        /// Jev's `target`, else the selection or click. `nil` when Jev said a new island.
        var target: Address? {
            if wantsNewIsland || refersToNothingOnBoard { return nil }
            return jevTarget ?? turn.anchors.first
        }

        /// `target` and `thing_on_board` none on a model-knowledge turn refer to nothing on the board. A click keeps what it clicked.
        var refersToNothingOnBoard: Bool {
            guard turn.source != .click, let answers, let none = answers.targetNone,
                  none >= t.nothingOnBoardCut,
                  let thing = answers.thingOnBoard, thing.value == JevAnswers.noneKey,
                  thing.confidence >= t.nothingOnBoardCut,
                  let source = answers.answerSource, source.value == .model,
                  source.confidence >= t.choiceConfidenceFloor else { return false }
            return true
        }

        var jevTarget: Address? {
            choice(answers?.target).flatMap { board.place(key: $0) }?.address
        }

        /// Jev's top `target` at any confidence. Read only when show is the top `turn_kind`.
        var topTarget: Address? {
            answers?.target.flatMap { board.place(key: $0.value) }.flatMap { $0.kind == .control ? nil : $0.address }
        }

        /// Jev's `thing_on_board` at the choice floor. Controls never count.
        var thingOnBoard: Address? {
            choice(answers?.thingOnBoard).flatMap { board.place(key: $0) }
                .flatMap { $0.kind == .control ? nil : $0.address }
                .flatMap { $0.surface == origin ? nil : $0 }
        }

        /// The island named by Jev's `target`, else `thing_on_board`; `nil` when neither is an island.
        var namedIsland: SurfaceID? {
            guard let surface = (jevTarget ?? thingOnBoard)?.surface,
                  board.places.contains(where: { $0.kind == .island && $0.address.surface == surface })
            else { return nil }
            return surface
        }

        /// Jev names an island other than `island` and its pasted `preview`.
        func namesOtherIsland(than island: SurfaceID, preview: SurfaceID? = nil) -> Bool {
            guard let named = namedIsland else { return false }
            return named != island && named != preview
        }

        /// Offers that carry no island never are.
        func offerIsAboutOtherIsland(_ offer: Offer) -> Bool {
            let island: SurfaceID? = switch offer.kind {
            case let .waysDeeper(surface, _, _): surface
            case let .walkOrFresh(root, _), let .restartWalk(root), let .continueWalk(root, _): root.surface
            default: nil
            }
            return island.map { namesOtherIsland(than: $0) } ?? false
        }

        /// Where a look moves the view: Jev's target, top target at the island-guess floor, a named diagram, best label match, then the subject island.
        var lookTarget: (Address, String)? {
            if let jevTarget { return (jevTarget, "target") }
            if let thingOnBoard { return (thingOnBoard, "thing_on_board") }
            if let top = answers?.target, top.confidence >= t.islandGuessFloor, let topTarget {
                return (topTarget, "top target")
            }
            if choice(answers?.namedFormat) == .diagram {
                let diagrams = board.places.filter { $0.structure == .diagram && $0.kind != .control }
                if let place = diagrams.last(where: { $0.address.surface == board.subjectIsland }) ?? diagrams.last {
                    return (place.address, "a diagram on the board")
                }
            }
            if let match = boardMatch() { return (match, "label match") }
            if let subject = board.subjectIsland { return (Address(surface: subject), "subject island") }
            return nil
        }

        /// The island this turn is a follow-up question of. It never counts as answering the turn.
        var origin: SurfaceID? {
            if let origin = turn.origin { return origin }
            let words = Decide.normalised(turn.text)
            guard !words.isEmpty else { return nil }
            return board.followUps.keys.sorted().first { surface in
                board.followUps[surface]?.contains { Decide.normalised($0) == words } == true
            }
        }

        /// Named or selected is a strong pick; anything else a guess.
        func placementPick(for plan: TurnPlan) -> ShowPick {
            if !turn.anchors.isEmpty { return ShowPick(.strong, "a selection") }
            let placed = placeRanking
            if placed.chosenByPerson, let taken = placed.taken {
                return ShowPick(.strong, "\(placed.evidence.rawValue)=\(taken.key)")
            }
            if wantsNewIsland { return ShowPick(.strong, "target=new_island") }
            if Decide.asksForNew(answers, t: t), plan.placement == .newIsland {
                return ShowPick(.strong, "asked for a new one")
            }
            if let named = jevTarget, named.surface != origin, plan.placeSurface == named.surface {
                return ShowPick(.strong, "target named it")
            }
            return ShowPick(.weak, "a guess")
        }

        var wantsNewIsland: Bool { choice(answers?.target) == JevAnswers.newIslandKey }

        func kind(of address: Address) -> BoardState.Place.Kind? {
            board.places.first { $0.address == address }?.kind
        }

        func isWhiteboard(_ address: Address) -> Bool {
            board.places.contains { $0.kind == .whiteboardElement && $0.address.surface == address.surface }
        }

        func blocks(of surface: SurfaceID) -> [Address] {
            if surface == board.subjectIsland, !board.subjectBlocks.isEmpty { return board.subjectBlocks }
            // A skill island's section places are not walk steps.
            return board.places.filter {
                $0.kind == .block && $0.address.surface == surface
                    && $0.key != BoardState.SkillIsland.sectionKey(surface, anchor: $0.address.part ?? "")
            }.map(\.address)
        }

        var whiteboardSurface: SurfaceID {
            board.places.first { $0.kind == .whiteboardElement }?.address.surface ?? "sketch-" + reservedID
        }

        /// Fixed by the turn, so the same input reserves the same addresses.
        var reservedID: String { String(turn.id.uuidString.lowercased().prefix(8)) }

        // MARK: The rules

        /// The plan, with how clearly Jev read the request when the plan acts on it.
        func decide() -> TurnPlan {
            // A workflow turn comes first, during a drawing period too.
            if var workflow = workflowTurn() {
                if board.drawingPeriod { workflow.drawingSpeech = .answered(turn.text) }
                return workflow
            }
            if let kept = keptWhileDrawing() { return kept }
            var plan = rules()
            if let line = plan.placeLine { plan.planNotes.append(line) }
            // Names the board's skill island so a recorded turn replays on the board it had.
            plan.planNotes.append(skillIslandLine)
            // A dispatch says whether the person asked to review its brief, so the reply side reads no review words.
            plan = reviewed(plan, asked: false)
            let review = whichActionShare(["show_brief"])
            plan.modelDispatchReviewAsked = review >= t.choiceConfidenceFloor
            plan.planNotes.append("[canvas review] model_dispatch show_brief=\(Self.f(review))"
                                  + " cut=\(t.choiceConfidenceFloor) asked=\(review >= t.choiceConfidenceFloor)")
            // While an agent run is prepared, new work is never sent without its own loop. A no to "send the brief now?" answers the run.
            let repliedToSendOffer: Bool = {
                guard case .sendLoopBrief = board.pendingOffer?.kind, case .offerReply = plan.intent else { return false }
                return true
            }()
            if turn.source != .click, let run = board.agentRun, run.isLive, plan.agentRun == nil, !repliedToSendOffer {
                let sends = plan.actions.contains { if case .dispatch = $0 { true } else { false } }
                if sends {
                    plan = agentRunOtherWork(run)
                } else if choice(answers?.agentRunMove) == .other {
                    plan.agentRun = .offTopic
                }
            }
            if turn.source != .click, let session = board.brainstorm, session.isLive, plan.brainstorm == nil,
               plan.agentRun == nil, !repliedToSendOffer {
                let sends = plan.actions.contains { if case .dispatch = $0 { true } else { false } }
                if sends {
                    plan = brainstormOtherWork(session)
                } else if answers?.brainstormMove?.value == .other,
                          (jevProbability(.brainstormMove, answers?.brainstormMove) ?? 0) >= Decide.agentRunRecommendationFloor {
                    plan.brainstorm = .offTopic
                }
            }
            if turn.source != .click, let session = board.decision, session.isLive, plan.decision == nil,
               plan.brainstorm == nil, plan.agentRun == nil, answers?.decideMove?.value == .other,
               (jevProbability(.decideMove, answers?.decideMove) ?? 0) >= Decide.agentRunRecommendationFloor {
                plan.decision = .offTopic
            }
            if board.drawingPeriod, plan.intent != .noise {
                plan.drawingSpeech = .answered(turn.text)
            }
            if let shown = showInsteadOfRefine(plan) { plan = shown }
            plan = continuingExampleAnswer(plan)
            // On the plan, not the island piece, so a pause piece the final plan keeps uses the final answers.
            plan.presentation = answers?.presentation
            // The agent-run send is the person's approval of a build brief, so the run may write whatever `changes_project` read on "Yes."
            if case .dispatched? = plan.agentRun {
                var presentation = plan.presentation ?? JevAnswers.Presentation()
                presentation.approvedBuild = true
                plan.presentation = presentation
                plan.planNotes.append("[canvas island-plan] loop send writes=approved changes_project="
                                      + "\(Self.p(answers?.changesProject)) cut=\(t.changesProjectCut)")
            }
            if let skill = plan.authorSkill {
                var presentation = plan.presentation ?? JevAnswers.Presentation()
                presentation.skill = JevAnswers.Choice(skill, confidence: 1)
                presentation.depth = plan.authorDepth
                presentation.sections = plan.authorSections
                presentation.companionOf = plan.authorCompanionOf
                presentation.exampleRecord = plan.authorExampleRecord
                presentation.whatIf = plan.authorWhatIf
                // A section island beside the pack's walk writes its walk section as a pointer,
                // only when its first pass holds it.
                if plan.pieces.contains(where: \.holdsSections),
                   let held = PresentationSkillRegistry.shared.skill(skill) {
                    presentation.whiteboardSection = TurnRules.pointerSection(held)
                }
                plan.presentation = presentation
            }
            // A format Decide chose is told to the author as the named format.
            if let format = plan.authorFormat {
                var presentation = plan.presentation ?? JevAnswers.Presentation()
                presentation.namedFormat = JevAnswers.Choice(format, confidence: 1)
                plan.presentation = presentation
            }
            if let subject = plan.twoWaySubject {
                var presentation = plan.presentation ?? JevAnswers.Presentation()
                presentation.twoWay = subject
                plan.presentation = presentation
            }
            // A turn that sends an agent carries the explanation way's picture with the run. Known gap: a "yes" to a held offer carries none.
            let shows = plan.explanation != nil || plan.pieces.contains { piece in
                if case .island = piece.content { return true }
                if case .whiteboard = piece.content { return true }
                return false
            }
            let dispatches = plan.actions.contains(where: { if case .dispatch = $0 { true } else { false } })
            if shows || dispatches, let layer = pictureLayer(plan) {
                plan.planNotes.append(layer.traceLine(group: dispatches ? "agent" : "answer"))
                if plan.authorFormat == nil, let format = foldedFormat(layer) {
                    var presentation = plan.presentation ?? JevAnswers.Presentation()
                    if format == .none {
                        presentation.namedFormat = JevAnswers.Choice(format, confidence: 1)
                    } else {
                        presentation.suggestedFormat = format
                    }
                    plan.presentation = presentation
                    plan.planNotes.append("[canvas island-plan] \(format == .none ? "named" : "suggested") format"
                                          + " by the picture layer format=\(format.rawValue) by=decide")
                }
            }
            if dispatches, let picture = carriedPicture(plan) {
                var presentation = plan.presentation ?? JevAnswers.Presentation()
                presentation.picture = picture
                plan.presentation = presentation
                plan.planNotes.append("[canvas island-plan] picture carried to the agent run " + picture.traceText)
            }
            if let score = answers?.oneReading?.score, score >= t.oneReadingAskBelow,
               ![.askToRepeat, .askWhichMeant].contains(plan.voiceBudget) {
                // A pack rule has already chosen what the words mean, so the voice is not told to name a reading.
                plan.reading = score.rounded() >= 3 || plan.authorSkill != nil ? .clear : .likely
            }
            return plan
        }

        /// A turn about a workflow: a person step's answer, run/cancel of a waiting plan, or words that compile a plan. Nil for any other turn.
        func workflowTurn() -> TurnPlan? {
            guard turn.source != .click, turn.text.contains(where: \.isLetter) else { return nil }
            let typed = turn.source == .typed
            // With parallel agent steps there is no question or sheet to read the stop from, so a stop naming the workflow stops it.
            if board.workflowRunning, Words.stopsNamedWorkflow(turn.text) {
                return plan(.workflow(.cancel), pieces: [], budget: .none)
            }
            // The decision's experiments wait for the pick; the decision's rules answer the step (one owner).
            if board.workflowQuestion != nil, board.decision?.awaitsPickInWorkflow != true {
                // Stop words are never read as a revise.
                if Words.stopsWorkflow(turn.text) { return plan(.workflow(.cancel), pieces: [], budget: .none) }
                // A question goes on to the rules even with a reply word; any other turn is the answer, as written.
                if !Words.asksWorkflowAsQuestion(turn.text),
                   Words.repliesToWorkflowStep(turn.text)
                    || !(asksToLookAtSomething || Decide.isBareReply(turn.text)) {
                    return plan(.workflow(.answer(turn.text)), pieces: [], budget: .none)
                }
            }
            if board.workflowCompiling, Words.cancelsWorkflow(turn.text) {
                return plan(.workflow(.cancel), pieces: [], budget: .none)
            }
            if board.workflowPending {
                if Words.confirmsWorkflow(turn.text) { return plan(.workflow(.run(typed: typed)), pieces: [], budget: .none) }
                if Words.cancelsWorkflow(turn.text) { return plan(.workflow(.cancel), pieces: [], budget: .none) }
            }
            // A saved workflow by name, only when a name matches. Words kept as thinking aloud are neither.
            let thinkingAloud = keptWhileDrawing() != nil
            if !thinkingAloud, let saved = Words.savedWorkflowRun(turn.text, names: board.savedWorkflowNames) {
                return plan(.workflow(.runSaved(name: saved.name, rest: saved.rest, typed: typed)), pieces: [],
                            budget: .none)
            }
            if !thinkingAloud, Words.asksForSavedWorkflows(turn.text) {
                return plan(.workflow(.listSaved), pieces: [], budget: .none)
            }
            if Words.asksToRunWorkflow(turn.text) || Words.describesWorkflow(turn.text)
                || (board.whiteboardSelected && Words.asksToRunSelection(turn.text)) {
                return plan(.workflow(.compile(turn.text, typed: typed)), pieces: [], budget: .none)
            }
            return nil
        }

        /// Typed turns and clicks are always meant for Canvas.
        var drawingSpeechAsked: Bool {
            board.drawingPeriod && turn.source == .speech
        }

        /// While drawing, words get no reply unless `drawing_speech` asks at
        /// `drawingSpeechReplyCut`; otherwise they are kept as context.
        func keptWhileDrawing() -> TurnPlan? {
            guard drawingSpeechAsked else { return nil }
            if let score = answers?.drawingSpeechAddressScore, score >= t.drawingSpeechReplyCut { return nil }
            // Jev decides; no word list reads the turn.
            if confidentRequest { return nil }
            var kept = plan(.noise, pieces: [], budget: .none)
            kept.drawingSpeech = .keptAsContext(turn.text)
            return kept
        }

        var confidentRequest: Bool {
            guard let kind = answers?.turnKind, kind.value == .respond || kind.value == .doWork,
                  kind.confidence >= t.drawingRequestCut,
                  let intelligible = answers?.requestIntelligible, intelligible >= t.requestIntelligible
            else { return false }
            return true
        }

        /// A spoken turn Jev reads as a show never refines a task.
        func showInsteadOfRefine(_ plan: TurnPlan) -> TurnPlan? {
            guard turn.source != .click, answers?.turnKind?.value == .show,
                  plan.actions.contains(where: {
                      if case let .send(ref) = $0 { ref.action == .refine } else { false }
                  }) else { return nil }
            // Nothing on the board to show and `open_task` names the running task: the words are for that agent.
            if topTarget == nil, namedOpenTask != nil { return nil }
            if let named = topTarget { return show(named) }
            return show()
        }

        /// Every turn takes this path: app-owned checks, L1, L2, L3 `rankedActionLayer`, L4 the
        /// action's builder.
        func rules() -> TurnPlan {
            // A pressed ask button does exactly what it says, ahead of every other rule.
            if let plan = pressedAsk() { return plan }
            if let line = board.guideLine {
                guard line.isEmpty else { return said(line) }
                // An empty guide line is the tour keeping the voice quiet.
                return plan(.noise, pieces: [], budget: .none)
            }
            if let quiet = guideTourNoise() { return quiet }
            // The guide tour's own question is answered ahead of every other rule.
            if case let .guide(question)? = board.pendingOffer?.kind { return guideAnswer(question) }
            if let plan = agentQuestionReply() { return plan }
            // Loop card and design doc buttons send fixed words, read here with no Jev.
            if let plan = loopClick() { return plan }
            if let plan = decisionClick() { return plan }
            if let plan = agentRunFillMyself() { return plan }
            if let plan = walkPullRequestClick() { return plan }
            if let plan = deepSketchWalkClick() { return plan }
            if let plan = boardOnly() { return plan }
            if let plan = clickPlan() { return plan }
            // No Jev answers: only the checks above decide.
            guard let answers else { return voiceOnly() }
            return heldForRest(fixedL1(answers) ?? fixedL2(answers) ?? rankedActionLayer())
        }

        func rankedActionLayer() -> TurnPlan {
            if case let .plan(made) = rankLoops() { return made }
            if case let .plan(made) = rankDocuments() { return made }
            switch rankWorkStart() {
            case let .plan(made):
                return made
            case let .handBack(note):
                return noted(buildAnswer(Decide.ActionCatalogue.handBack), note)
            }
        }

        /// Raw `which_action` mass of the eligible look forms, not the rescaled share: rescaling would lower the cut.
        var asksToLookAtSomething: Bool {
            guard let shares = whichActionProbabilities else { return false }
            let forms = (actionRanking.mergedEntry("show")?.formOrder ?? []).filter(ActionCatalogue.lookKeys.contains)
            let look = forms.reduce(0) { sum, form in
                sum + shares.filter { ActionCatalogue.normalised($0.key) == form }.values.reduce(0, +)
            }
            return look >= t.choiceConfidenceFloor
        }

        /// Decided from the board alone and final for a click. A walk step button moves the walk; it is not a refine.
        func boardOnly() -> TurnPlan? {
            guard turn.source == .click else { return nil }
            let walks = board.walks.walks(for: person)
            for anchor in turn.anchors {
                if let index = walks.lastIndex(where: { $0.steps.contains(anchor) }),
                   let step = walks[index].steps.firstIndex(of: anchor) {
                    return self.step(.goto(step), on: walks[index])
                }
                if let place = board.places.first(where: { $0.address == anchor }), place.kind == .control,
                   let walk = walks.last(where: { $0.root.surface == anchor.surface }) {
                    return step(place.control ?? .next, on: walk)
                }
            }
            for anchor in turn.anchors {
                if let task = board.openTasks.first(where: { owns($0, anchor) }) {
                    let ref = TaskRef(task: task.id, action: .refine)
                    return plan(.work(ref), pieces: [], budget: .none, actions: [.send(ref)])
                }
            }
            return nil
        }

        /// A button does exactly what it says, with no Jev guess.
        func clickPlan() -> TurnPlan? {
            guard turn.source == .click else { return nil }
            if Decide.normalised(turn.text) == Decide.normalised(Notepad.sendTurnWords) {
                var made = sendNotepadPlan(writing: openNotepad != nil) ?? said(Line.notepadEmpty)
                made.planNotes.append("[canvas island-plan] click button=notepad_send action=send_document")
                return made
            }
            if let made = packJobPlan() { return made }
            if let made = packOfferClick() { return made }
            if LoopClick(turn.text) != nil || DecisionIsland.click(turn.text) != nil {
                var made = said(Line.cardClosed)
                made.planNotes.append("[canvas island-plan] click button=closed_card action=say")
                return made
            }
            return chipAnswer()
        }

        /// A chip naming one of the pack's offers takes that way deeper, as a yes would.
        func packOfferClick() -> TurnPlan? {
            let registry = PresentationSkillRegistry.shared
            let held = board.skillIsland.flatMap { island in
                turn.origin == nil || turn.origin == island.surface ? registry.skill(island.skill) : nil
            }
            guard let skill = held ?? packWalkWithoutIsland?.skill,
                  let offer = skill.presentation.offers.first(where: {
                      Decide.normalised($0.says) == Decide.normalised(turn.text)
                  }),
                  var made = wayDeeper(offer.id, pr: nil) else { return nil }
            made.planNotes.append("[canvas island-plan] click button=pack_offer offer=\(offer.id) action=\(offer.action)")
            return made
        }

        /// A chip adds to the clicked island when it takes an answer; otherwise a new island.
        func chipAnswer() -> TurnPlan {
            let clicked = turn.anchors.first ?? turn.origin.map { Address(surface: $0) }
            let onBoard = clicked.flatMap { takesAnswer($0.surface) ? $0 : nil }
            var made = island(amend: onBoard)
            made.planNotes.append("[canvas island-plan] click chip answered on="
                                  + (onBoard.map { $0.traceName } ?? "new_island")
                                  + " words=\"\(turn.text.prefix(60))\"")
            return made
        }

        /// A task that owns a whole surface owns a click on the whole surface.
        func owns(_ task: BoardState.OpenTask, _ address: Address) -> Bool {
            task.anchors.contains(address)
        }

        /// `one_reading` below its cut asks instead of acting. Never on a click.
        func askWhichReading() -> TurnPlan? {
            guard turn.source != .click, let score = answers?.oneReading?.score, score < t.oneReadingAskBelow
            else { return nil }
            let kind = choice(answers?.turnKind)
            guard kind == nil || kind == .respond || kind == .show || kind == .doWork,
                  (answers?.taskAction?.value ?? .new) == .new else { return nil }
            // Work with an unstated task is asked about in the fixed line, never in a free voice reply.
            if kind == .doWork, let specified = answers?.taskSpecified, specified < t.taskSpecified {
                return unclearWork()
            }
            return plan(.answer, pieces: [voice()], budget: score < 0.5 ? .askToRepeat : .askWhichMeant)
        }

        /// Browser elements are edited in their source project, never by the island author.
        func editPreviewSource() -> TurnPlan? {
            guard turn.source != .click, board.caret == nil,
                  let preview = board.previewSelection,
                  preview.projectPath != nil,
                  (try? PreviewURLPolicy.validatedURL(preview.pageURL)) != nil else { return nil }
            // A lingering webpage selection cannot redirect an explicit diagram, document or whiteboard edit.
            if let named = choice(answers?.namedPlace), named == .whiteboard { return nil }
            if !turn.anchors.isEmpty,
               !turn.anchors.contains(where: { $0.surface == preview.islandID }) { return nil }
            if let named = jevTarget, named.surface != preview.islandID { return nil }
            return dispatch()
        }

        var namedOpenTask: BoardState.OpenTask? {
            choice(answers?.openTask).flatMap { board.openTask(key: $0) }
        }

        /// A held offer about the task, or a selected or clicked block it wrote.
        var pointedTask: UUID? {
            if case let .consent(task) = board.pendingOffer?.kind,
               board.openTasks.contains(where: { $0.id == task }) {
                return task
            }
            for anchor in turn.anchors {
                if let task = board.openTasks.first(where: { owns($0, anchor) }) { return task.id }
            }
            return nil
        }

        /// When the thing the person wants to see is on the board, the view moves there and nothing is sent. New work on it goes on to other rules.
        func showThingOnBoard() -> TurnPlan? {
            guard turn.source != .click, turn.anchors.isEmpty, !wantsNewIsland, let place = thingOnBoard else {
                return nil
            }
            let kind = choice(answers?.turnKind) ?? .respond
            guard kind == .doWork || kind == .show || kind == .respond else { return nil }
            let purpose = choice(answers?.purpose)
            if purpose == .changeBoard { return nil }
            let walked = answers?.walkSubject.flatMap { subject in
                subject.confidence >= t.walkSubjectCut ? board.place(key: subject.value)?.address : nil
            }
            let namesSame = [walked, jevTarget].contains { $0?.surface == place.surface }
            let wantsToSee = purpose == .seeThing || purpose == .findOnBoard || kind == .show
                || (kind == .doWork && namesSame)
            guard wantsToSee else { return nil }
            if let redrawn = redrawOnPlace(place) { return redrawn }
            var shown = plan(.show(place), pieces: [line(Line.alreadyOnBoard)], budget: .none, actions: [.show(place)])
            shown.lookDecision = "[canvas island-plan] thing on board shown to=\(place.surface)"
                + "\(place.part.map { "#\($0)" } ?? "") kind=\(kind.rawValue) purpose=\(purpose?.rawValue ?? "none")"
            return shown
        }

        /// `named_place` names another surface than the one holding the picture: redraw it there from the board's example record. `nil` when it is already there.
        func redrawOnPlace(_ place: Address) -> TurnPlan? {
            let placed = placeRanking
            let named = placed.evidence == .namedPlace ? placed.taken : nil
            let onWhiteboard = isWhiteboard(place)
            let toWhiteboard = named == .whiteboard && !onWhiteboard
            let toIsland = (named?.isIsland ?? false) && onWhiteboard
            func note(_ outcome: String) -> String {
                "[canvas island-plan] route=redraw_on_place place=\(named?.key ?? "none")"
                    + " thing=\(place.surface) on=\(onWhiteboard ? "whiteboard" : "island") outcome=\(outcome)"
                    + " | " + placed.traceLine(group: "redraw")
            }
            guard toWhiteboard || toIsland else {
                if named != nil { Trace.line(note("shown_where_it_is")) }
                return nil
            }
            let selection = explainSelection(namedWhiteboard: toWhiteboard)
            var explanation = selection.explanation
                ?? Explanation(main: .stateWalk, place: .whiteboard, newcomer: answers?.newcomer ?? 0)
            explanation.place = toWhiteboard ? .whiteboard : .island
            explanation.forced = true
            var made = toWhiteboard ? processPlan(explanation) : explainedIsland(explanation)
            made.explanation = explanation
            made.explainDecision = selection.traceLine
            // Walk the record the island's walk played, minus holders that only point at flowchart nodes; with nothing left, write a new example and keep grounding.
            let wasGrounding = made.grounding
            let redraw: (record: ExampleRecord?, pointers: [String])? =
                toWhiteboard ? board.walkedExamples[place.surface]?.forWhiteboardRedraw() : nil
            let walked: ExampleRecord? = redraw?.record
            var pointerNote = "none"
            if let redraw = redraw, !redraw.pointers.isEmpty {
                pointerNote = redraw.pointers.joined(separator: ",") + (walked == nil ? " nothing_left_to_walk" : "")
            }
            if walked != nil {
                made.redrawOf = place
                made.grounding = .covered
                made.specificUncovered = false
            }
            let record = board.packWalk?.record ?? board.exampleRecord
            if let held = Self.heldPack(board) {
                made.authorSkill = PresentationSkill.normalisedID(held.skill.id)
                made.packWalk = .init(skill: PresentationSkill.normalisedID(held.skill.id),
                                      subject: board.packWalk?.subject ?? board.skillIsland?.subject ?? turn.text,
                                      record: record, focus: board.packWalk?.focus)
            } else if let record {
                made.authorExampleRecord = record
            }
            made.planNotes.append(note("redraw:\(toWhiteboard ? "whiteboard" : "island")")
                                  + " way=\(explanation.main.rawValue) record=\(record == nil ? "none" : "held")"
                                  + " walked_record=\(walked.map { "held steps=\($0.steps.count)" } ?? "none")"
                                  + " pointer_holders=\(pointerNote)"
                                  + " redraw_of=\(made.redrawOf?.surface ?? "none")"
                                  + " grounding=\(made.grounding) was=\(wasGrounding)")
            return made
        }

        /// A refine Jev did not place while an unsent brief and a running task could both take it: Canvas asks which.
        func askBriefOrTask(_ task: UUID?) -> TurnPlan? {
            guard choice(answers?.openTask) == nil, let task,
                  let running = board.openTasks.first(where: { $0.id == task }),
                  board.unsentBriefs.count == 1, let brief = board.unsentBriefs.first else { return nil }
            let title = brief.title.trimmingCharacters(in: .whitespaces)
            let briefName = title.isEmpty ? "the brief"
                : title.lowercased().contains("brief") ? "the \(title)" : "the \(title) brief"
            let taskName = Self.shortTitle(running.brief)
            return said("Is that for \(briefName), or for the agent working on \(taskName)?")
        }

        static func shortTitle(_ brief: String) -> String {
            let words = brief.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ")
            return words.isEmpty ? "the task" : "\"\(words)\""
        }

        /// Words that add to an unsent brief or continue the just-made request go there; never an
        /// older brief that only has focus.
        func attach() -> TurnPlan? {
            guard turn.source != .click, turn.anchors.isEmpty, board.pendingOffer == nil else { return nil }
            let kind = choice(answers?.turnKind)
            guard kind != .control, kind != .noise, kind != .answerToOffer, kind != .show else { return nil }
            let refines = answers?.taskAction.map {
                $0.value == .refine && $0.confidence >= t.taskActionCut(.refine)
            } ?? false
            if refines, let key = answers?.openTask?.value, let brief = board.unsentBrief(key: key) {
                return attachEdit(brief)
            }
            guard let request = board.justMadeRequest else { return nil }
            if let key = answers?.openTask?.value, let named = board.openTask(key: key), named.id != request {
                return nil
            }
            if let brief = board.editables.first(where: { $0.sendable && $0.request == request }) {
                return attachEdit(brief)
            }
            guard board.openTasks.contains(where: { $0.id == request }) else { return nil }
            let ref = TaskRef(task: request, action: .refine)
            var plan = plan(.work(ref), pieces: [], budget: .none, actions: [.send(ref)])
            plan.briefDecision = attachTrace("task")
            return plan
        }

        /// On the part Jev names, else the part edited last, else the task part. Added content takes Jev's `block_shape`.
        func attachEdit(_ brief: BoardState.EditableSurface) -> TurnPlan? {
            var plan: TurnPlan
            if brief.surface == documentEditTarget?.surface {
                plan = edit()
            } else {
                let named = choice(answers?.whichPart).flatMap { key in brief.blocks.first { $0.key == key } }
                let last = brief.lastEdited.flatMap { key in brief.blocks.first { $0.key == key } }
                guard let part = named ?? last ?? brief.blocks.first else { return nil }
                plan = editPlan(Address(surface: brief.surface, part: part.key), mode: .instruct, words: heardWords)
            }
            if case .edit = plan.intent, plan.blockShape == nil {
                plan.blockShape = choice(answers?.blockShape).flatMap { $0 == .keep ? nil : $0 }
            }
            plan.briefDecision = attachTrace("surface")
            return plan
        }

        func attachTrace(_ attach: String) -> String {
            BriefReviewPolicy.traceLine(outcome: "attach",
                                        BriefReviewSignals(asked: false, detailed: answers?.detailedBrief,
                                                           specified: answers?.taskSpecified),
                                        attach: attach)
        }

        // MARK: Offers

        /// Marked `answersOffer` so Decide clears the offer whatever the plan's intent.
        func accept(_ offer: Offer) -> TurnPlan? {
            acceptPlan(offer).map { answering(.accept, $0) }
        }

        func answering(_ reply: OfferReply, _ made: TurnPlan) -> TurnPlan {
            var marked = made
            marked.answersOffer = reply
            return marked
        }

        private func acceptPlan(_ offer: Offer) -> TurnPlan? {
            if let plan = acceptCombined(offer) { return plan }
            // A bare yes picks neither; asked again.
            if case let .brainstormOrOneShot(request) = offer.kind {
                let asked = Line.brainstormOrOneShotAgain
                return said(asked, offer: Offer(asked: asked, kind: .brainstormOrOneShot(request: request)))
            }
            // A yes to "Should I X, or Y?" picks neither; asked again.
            if case let .chooseAction(first, second, request) = offer.kind {
                return askToChoose(first, second, request: request, again: true)
            }
            // A yes to "which island?" picks neither; asked again.
            if case let .chooseIsland(first, second, request, forAnswer) = offer.kind {
                return askWhichIsland(first, second, request: request, again: true, forAnswer: forAnswer)
            }
            if case let .decideFork(fork) = offer.kind { return decideForkAccepted(fork) }
            // "Send the brief now?" yes: the card's Send the brief step.
            if case let .sendLoopBrief(pack, _) = offer.kind { return loopSendOfferAccepted(pack) }
            // The walk says its own steps, so the voice says nothing; staging or `LoopNarrator.answerStaged` resumes it.
            if case let .continueWalk(root, _) = offer.kind {
                guard let walk = board.walks.walk(root: root, for: person) else {
                    return plan(.offerReply(.accept), pieces: [], budget: .none)
                }
                let next = (walk.pausedAt ?? walk.cursor ?? -1) + 1
                return plan(.offerReply(.accept), pieces: [], budget: .none,
                            actions: walk.steps.indices.contains(next) ? [.show(walk.steps[next])] : [])
            }
            if case let .restartWalk(root) = offer.kind {
                guard let walk = board.walks.walk(root: root, for: person) else { return nil }
                // After the person changed the drawing, the old steps are stale; the walk is written again.
                if offer.afterEdit, let rewritten = rewalk(walk) { return rewritten }
                var restarted = narrated(walk, startOver: true)
                restarted.intent = .offerReply(.accept)
                return restarted
            }
            guard let intent = offer.onAccept else { return nil }
            switch intent {
            case var .work(ref) where ref.task == nil:
                ref.brief = offer.brief
                return said(Line.offerAccepted, intent: .offerReply(.accept), actions: [.dispatch(ref)])
            case let .work(ref):
                return plan(.offerReply(.accept), pieces: [], budget: .none, actions: [.send(ref)])
            case let .show(address):
                // Only the view moves; the voice says nothing.
                return plan(.offerReply(.accept), pieces: [], budget: .none, actions: [.show(address)])
            case .answer:
                return plan(.offerReply(.accept), pieces: [voice()], budget: .full)
            case let .control(control, root):
                if let root, let walk = board.walks.walk(root: root, for: person) {
                    var stepped = step(control, on: walk)
                    stepped.intent = .offerReply(.accept)
                    return stepped
                }
                return nil
            default:
                return nil
            }
        }

        /// Partly understood words: the voice asks its best guess back, held as a `.meaning` offer.
        func guessMeaning() -> TurnPlan {
            plan(.answer, pieces: [voice()], budget: .guessMeaning)
        }

        func declined() -> TurnPlan {
            plan(.offerReply(.decline), pieces: [voice()], budget: .oneAcknowledgingLine)
        }

        // MARK: Control

        /// The walk Jev named, else the anchor's, else the person's last shown walk.
        var controlledWalk: Walk? {
            let walks = board.walks
            if let key = choice(answers?.walkRoot), let walk = board.walk(key: key, for: person) { return walk }
            for anchor in turn.anchors {
                if let walk = walks.walks(for: person).last(where: {
                    $0.root == anchor || $0.steps.contains(anchor) || $0.root.surface == anchor.surface
                }) { return walk }
            }
            return walks.lastShown(for: person)
        }

        /// `forced`: the control L2 read; `nil` reads `control_kind` at the choice floor.
        func control(_ forced: JevAnswers.ControlKind? = nil) -> TurnPlan {
            // A control kind Jev is unsure of goes to the held pack's next layer, else a reply; only a sure stop (or no answer) stops.
            if forced == nil, answers?.controlKind != nil, choice(answers?.controlKind) == nil {
                if let plan = heldPackFollowUp(allowsControl: true) { return plan }
                var made = respond()
                made.planNotes.append("[canvas island-plan] unsure control answered as a reply control_kind="
                                      + (answers?.controlKind.map { "\($0.value.rawValue)@"
                                          + String(format: "%.2f", $0.confidence) } ?? "unanswered"))
                return made
            }
            let kind = forced ?? choice(answers?.controlKind) ?? .stop
            switch kind {
            case .none:
                // Jev said not a control: answer it, never stop or resize.
                return respond()
            case .maximize, .restore:
                return resize(kind)
            case .startServer, .stopServer, .pressButton, .present, .exitPresent:
                return islandControl(kind) ?? respond()
            case .stop:
                // A stopped task's receipt is spoken by the app, so Canvas says nothing.
                if let task = stoppedTask() { return stopped(task) }
                return said(Line.stopped, intent: .control(.stop, root: nil), actions: [.stopSpeaking])
            case .pause:
                return plan(.control(.pause, root: controlledWalk?.root), pieces: [], budget: .none,
                            actions: [.stopSpeaking])
            case .undo:
                guard let target = board.editTarget else { return respond() }
                return plan(.undo(Address(surface: target.surface, part: namedPart(in: target)?.key)),
                            pieces: [line(Line.putBack)], budget: .none)
            case .doneWriting:
                guard let surface = board.writingFocus ?? board.editTarget?.surface else { return respond() }
                return plan(.endFocus(surface), pieces: [], budget: .none)
            case .next, .back, .goto, .startOver, .resume:
                // A deck island in view or named pages instead of walking.
                if let plan = deckPage(kind) { return plan }
                guard let walk = controlledWalk else {
                    if kind == .next, let plan = startWalk() { return plan }
                    return respond()
                }
                let control: WalkControl
                switch kind {
                case .next: control = .next
                case .back: control = .back
                case .resume: control = .resume
                case .startOver: control = .goto(0)
                default:
                    guard let key = choice(answers?.gotoStep),
                          let index = walk.steps.firstIndex(where: { Decide.BoardState.sameKey($0.optionKey, key) }) else { return respond() }
                    control = .goto(index)
                }
                return step(control, on: walk)
            }
        }

        /// While the guide tour owns the call, a turn Jev reads as noise gets no reply.
        func guideTourNoise() -> TurnPlan? {
            guard board.guideTour, turn.source != .click, !turn.typed,
                  let kind = answers?.turnKind, kind.value == .noise,
                  kind.confidence >= t.choiceConfidenceFloor else { return nil }
            return plan(.noise, pieces: [], budget: .none)
        }

        /// Answers a guide tour question from Jev alone: sure yes, sure no or a named option; anything else the voice asks again. The tour never guesses.
        func guideAnswer(_ question: GuideQuestion) -> TurnPlan {
            // The tour's question stays open; no reply-plan lines of its own.
            func voiceOnly(_ budget: VoiceBudget) -> TurnPlan {
                var plan = self.voiceOnly(budget)
                plan.guideSpeaks = true
                return plan
            }
            guard let answers else { return voiceOnly(.short) }
            func accepted() -> TurnPlan {
                said(question.acceptLine, intent: .offerReply(.accept), actions: [.guide(.accept(question.kind))])
            }
            func declinedByTour() -> TurnPlan {
                said(question.declineLine, intent: .offerReply(.decline), actions: [.guide(.decline(question.kind))])
            }
            switch question.kind {
            case .pickBoard:
                if let key = choice(answers.offerChoice), key != JevAnswers.noneKey,
                   let option = question.options.first(where: { $0.key == key }) {
                    return said(question.acceptLine, intent: .offerReply(.accept), actions: [.guide(.pick(option.key))])
                }
                return voiceOnly(.short)
            case .agentOffer:
                break
            }
            if acceptsOffer { return accepted() }
            if repliesToOffer, let accepts = answers.acceptsPendingOffer, accepts <= t.declinesPendingOffer {
                return declinedByTour()
            }
            return voiceOnly(.short)
        }

        /// Maximize: Jev's `target`, else the selection, else the island in view; none, Canvas asks. Restore leaves fill.
        func resize(_ kind: JevAnswers.ControlKind) -> TurnPlan {
            // A fixed line puts the resize in history, so the voice knows the request is done.
            if kind == .restore {
                return said("Back to the board.", intent: .restorePresentation, actions: [.restorePresentation])
            }
            // A sure maximize names its window with Jev's top `target` at any confidence, as a show does.
            guard let surface = jevTarget?.surface ?? topTarget?.surface ?? turn.anchors.first?.surface
                    ?? board.islandInView else {
                return said(Line.whichWindow)
            }
            let island = Address(surface: surface)
            return said("Maximized.", intent: .present(island), actions: [.present(island)])
        }

        /// A weak target guess ranks after the only waiting served island, so "start the server" starts the stopped one. `nil` when none applies.
        func serve(_ kind: JevAnswers.ControlKind) -> TurnPlan? {
            let served = board.servedIslands
            guard !served.isEmpty else { return nil }
            let stopping = kind == .stopServer
            func servedIsland(_ addresses: [Address?]) -> BoardState.ServedIsland? {
                addresses.compactMap { $0 }
                    .lazy.compactMap { address in served.first { $0.surface == address.surface } }.first
            }
            let named = servedIsland([jevTarget, turn.anchors.first])
            let waiting = served.filter { stopping ? $0.state == .up : $0.state != .up }
            guard let island = named ?? (waiting.count == 1 ? waiting.first : nil)
                    ?? servedIsland([topTarget])
                    ?? served.first(where: { $0.surface == board.islandInView }) else { return nil }
            let control: ServeControl = stopping ? .stop : island.state == .up ? .restart : .start
            let address = Address(surface: island.surface)
            return said(Line.served(control, title: island.title), intent: .serve(control, address),
                        actions: [.serve(control, address)])
        }

        /// `nil` when neither is a deck, so the control is read as usual.
        var deckIsland: BoardState.ServedIsland? {
            let decks = board.servedIslands.filter(\.isDeck)
            guard !decks.isEmpty else { return nil }
            let named = [jevTarget, turn.anchors.first].compactMap { $0 }
                .lazy.compactMap { address in decks.first { $0.surface == address.surface } }.first
            return named ?? decks.first { $0.surface == board.islandInView }
        }

        /// `nil` when no island fits, so the turn is read as usual.
        func islandControl(_ kind: JevAnswers.ControlKind) -> TurnPlan? {
            switch kind {
            case .startServer, .stopServer:
                return serve(kind)
            case .present, .exitPresent:
                guard let deck = deckIsland else { return nil }
                let control: ServeControl = kind == .present ? .present : .exitPresent
                let address = Address(surface: deck.surface)
                let fill: Action = kind == .present ? .present(address) : .restorePresentation
                var made = said(Line.served(control, title: deck.title), intent: .serve(control, address),
                                actions: [.serve(control, address), fill])
                made.planNotes.append("[canvas island-plan] deck control=\(control.rawValue) island=\(deck.surface)")
                return made
            case .pressButton:
                return pressButton()
            default:
                return nil
            }
        }

        /// The page number is the one the person said (`Decide.spokenNumber`); none, and the control is read as usual.
        func deckPage(_ kind: JevAnswers.ControlKind) -> TurnPlan? {
            guard let deck = deckIsland else { return nil }
            let control: ServeControl
            switch kind {
            case .next: control = .next
            case .back: control = .previous
            case .startOver: control = .page(1)
            case .goto:
                guard let number = Decide.spokenNumber(in: turn.text) else { return nil }
                control = .page(number)
            default: return nil
            }
            let address = Address(surface: deck.surface)
            var made = said(Line.served(control, title: deck.title), intent: .serve(control, address),
                            actions: [.serve(control, address)])
            made.planNotes.append("[canvas island-plan] deck page control=\(control.rawValue) island=\(deck.surface)")
            return made
        }

        /// One button presses it; several, the one whose first word was said; else Canvas asks which.
        func pressButton() -> TurnPlan? {
            let islands = board.servedIslands.filter { !$0.buttons.isEmpty }
            guard !islands.isEmpty else { return nil }
            let named = [jevTarget, turn.anchors.first].compactMap { $0 }
                .lazy.compactMap { address in islands.first { $0.surface == address.surface } }.first
            guard let island = named ?? islands.first(where: { $0.surface == board.islandInView })
                    ?? (islands.count == 1 ? islands.first : nil) else { return nil }
            let words = Set(turn.text.lowercased().split { !$0.isLetter }.map(String.init))
            let said = island.buttons.filter { control in
                Decide.buttonWords(control).contains { words.contains($0) }
            }
            let address = Address(surface: island.surface)
            guard let control = island.buttons.count == 1 ? island.buttons.first : said.count == 1 ? said.first : nil else {
                let titles = island.buttons.compactMap(\.buttonTitle)
                return self.said(Line.whichButton(titles))
            }
            var made = self.said(Line.served(control, title: island.title), intent: .serve(control, address),
                                 actions: [.serve(control, address)])
            made.planNotes.append("[canvas island-plan] press button=\(control.rawValue) island=\(island.surface)"
                                  + " buttons=\(island.buttons.map(\.rawValue).joined(separator: ","))")
            return made
        }

        /// The lowest of `wants_website`, `url_known` and `best_route` open_page share. `nil`
        /// unless all three answered.
        var browserConfidence: Double? {
            guard let answers, let wants = answers.wantsWebsite, let known = answers.urlKnown,
                  let route = routeShare(.openPage) else { return nil }
            return Swift.min(wants, known, route)
        }

        /// The lower of `wants_website` and `best_route` operate_page. The agent finds the page.
        var operateConfidence: Double? {
            guard let wants = answers?.wantsWebsite, let route = routeShare(.operatePage) else { return nil }
            return Swift.min(wants, route)
        }

        func routeShare(_ route: JevAnswers.BestRoute) -> Double? {
            let top = answers?.bestRoute.map { (value: $0.value.rawValue, confidence: $0.confidence) }
            return probability(.bestRoute, route.rawValue, top: top)
        }

        /// The app checks that it is a live tab before using it.
        var targetTab: String? {
            guard let target = answers?.target,
                  let share = probability(.target, target.value, top: (target.value, target.confidence)),
                  share >= 0.5, let place = board.place(key: target.value), place.kind == .island else { return nil }
            return place.address.surface
        }

        /// `browserConfidence` at `browserAct` opens the tab; between `browserAsk` and it, Canvas asks. Otherwise `nil` and other rules read the turn.
        func browserTab() -> TurnPlan? {
            // Only while "Browse websites by voice" is on.
            guard t.browsesWebByVoice else { return nil }
            if let score = browserConfidence {
                if score >= t.browserAct { return openBrowser() }
                if score >= t.browserAsk, answers?.bestRoute?.value == .openPage, turn.source != .click {
                    let asked = Line.openInBrowser
                    return said(asked, offer: Offer(asked: asked, kind: .openInBrowser(request: turn.text)))
                }
            }
            return operatePage()
        }

        /// The voice model writes the url via `open_browser_tab`; with no usable url Canvas asks
        /// which page.
        func openBrowser() -> TurnPlan {
            var made = plan(.openBrowser, pieces: [voice()], budget: .oneAcknowledgingLine,
                            actions: [.openBrowserTab(turn.text)])
            made.browserTarget = targetTab
            return made
        }

        /// `operateConfidence` at `browserAct` sends the work to an agent; between `browserAsk` and it, Canvas asks first.
        func operatePage() -> TurnPlan? {
            guard t.browsesWebByVoice, let score = operateConfidence else { return nil }
            let brief = Self.operateBrief(turn.text)
            if score >= t.browserAct { return operate(brief: brief, tab: targetTab) }
            guard score >= t.browserAsk, answers?.bestRoute?.value == .operatePage, turn.source != .click else {
                return nil
            }
            let asked = Line.operateOnWebsite
            return said(asked, offer: Offer(asked: asked, kind: .operateOnWebsite(brief: brief, tab: targetTab)))
        }

        static func operateBrief(_ words: String) -> String {
            words + "\n\nDo this on the website for the person, with the bicycle_browser tools "
                + "(browser_tabs, browser_snapshot, browser_click, browser_type, browser_navigate). "
                + "Use a browser tab already on the board when it shows the site; open a new one with "
                + "browser_open only when none does."
        }

        func operate(brief: String, tab: String?) -> TurnPlan {
            var made = dispatch(brief: brief)
            made.briefDecision = "operate page tab=" + (tab ?? "none")
            return made
        }

        /// `stopMass` at the stop cut ends the named or pointed task. A bare stop word ends the one running task only while Canvas is silent and no walk is shown.
        func stoppedTask() -> UUID? {
            if let mass = stopMass, mass >= t.stopsRunningTask {
                // open_task none never picks one.
                return namedOpenTask?.id ?? pointedTask
            }
            // When Jev read the open tasks, open_task none stands.
            guard answers?.taskAction == nil, answers?.openTask == nil,
                  Words.isGenericStop(turn.text), !board.speaking, board.lastShownWalk(for: person) == nil,
                  board.openTasks.count == 1 else { return nil }
            return board.openTasks[0].id
        }

        /// Stop and cancel are one action on a running task: their `task_action` shares added. `nil` when unanswered.
        var stopMass: Double? {
            guard let action = answers?.taskAction else { return nil }
            let top = (value: action.value.rawValue, confidence: action.confidence)
            let stop = probability(.taskAction, TaskAction.stop.rawValue, top: top) ?? 0
            let cancel = probability(.taskAction, TaskAction.cancel.rawValue, top: top) ?? 0
            return Swift.min(stop + cancel, 1)
        }

        /// The app speaks the receipt, so Canvas says nothing.
        func stopped(_ task: UUID) -> TurnPlan {
            let ref = TaskRef(task: task, action: .stop)
            return plan(.work(ref), pieces: [], budget: .none, actions: [.stopSpeaking, .send(ref)])
        }

        /// `stopMass` between the ask and stop cuts, or at the stop cut with no task named: Canvas asks which or whether to stop.
        func askToStop() -> TurnPlan? {
            guard turn.source != .click, !board.openTasks.isEmpty, let mass = stopMass,
                  mass >= t.stopsRunningTaskAsk else { return nil }
            if mass >= t.stopsRunningTask, stoppedTask() != nil { return nil }
            let pointed = pointedTask.flatMap { id in board.openTasks.first { $0.id == id } }
            if let task = namedOpenTask ?? pointed ?? (board.openTasks.count == 1 ? board.openTasks[0] : nil) {
                let asked = Line.stopTask(task.taskLabel)
                return said(asked, offer: Offer(asked: asked, kind: .stopTask(task: task.id)))
            }
            let asked = Line.whichTaskToStop(board.openTasks.compactMap(\.taskLabel))
            return said(asked, offer: Offer(asked: asked, kind: .stopTask(task: nil)))
        }

        /// The cursor moves, the view follows, and the voice narrates the step.
        func step(_ control: WalkControl, on walk: Walk) -> TurnPlan {
            var walks = board.walks
            var shown: Address?
            switch control {
            case .next:
                switch walks.next(root: walk.root, for: person) {
                case let .moved(address): shown = address
                case let .finished(_, nowShowing): shown = nowShowing
                case .noWalk: shown = nil
                }
            case .back: shown = walks.back(root: walk.root, for: person)
            case let .goto(index): shown = walks.goto(index, root: walk.root, for: person)
            case .resume:
                let next = (walk.cursor ?? -1) + 1
                shown = walk.steps.indices.contains(next) ? walk.steps[next] : walk.current
            case .pause, .stop: shown = nil
            }
            return plan(.control(control, root: walk.root), pieces: [voice(about: shown)], budget: .short,
                        actions: shown.map { [.show($0)] } ?? [])
        }

        /// "Next" with no walk: one step over the selected, in-view or subject island from the saved cursor.
        func startWalk() -> TurnPlan? {
            let surface = turn.anchors.first?.surface ?? board.islandInView ?? board.subjectIsland
            guard let surface, let walk = islandWalk(over: surface) else { return nil }
            let index = (walk.cursor ?? -1) + 1
            guard walk.steps.indices.contains(index) else { return nil }
            let shown = walk.steps[index]
            return plan(.control(.next, root: walk.root), pieces: [voice(about: shown)], budget: .short,
                        actions: [.show(shown)], walk: walk)
        }

        /// `nil` on a whiteboard or an island with no blocks.
        func islandWalk(over surface: SurfaceID) -> Walk? {
            let root = Address(surface: surface)
            guard !isWhiteboard(root) else { return nil }
            // A flowchart island is walked box by box in arrow order, grouping boxes past
            // `Walk.maxSteps`.
            let flow = board.flowWalkGroups(surface).compactMap(\.first)
            if !flow.isEmpty {
                if let saved = board.walks.walk(root: root, for: person), saved.steps == flow { return saved }
                return Walk(root: root, steps: flow, label: board.places.first { $0.address == root }?.label)
            }
            if let saved = board.walks.walk(root: root, for: person) { return saved }
            let steps = blocks(of: surface)
            guard !steps.isEmpty else { return nil }
            return Walk(root: root, steps: steps, label: board.places.first { $0.address == root }?.label)
        }

        /// Jev's `target` at the floor, else the selection, else Jev's top `target` at any confidence.
        var islandTarget: SurfaceID? {
            guard let named = target ?? topTarget, !isWhiteboard(named) else { return nil }
            let surface = named.surface
            let isIsland = board.places.contains { $0.address.surface == surface && $0.kind != .whiteboardElement }
                || surface == board.subjectIsland
            return isIsland ? surface : nil
        }

        /// Walk-through read from Jev: control continue/next, or `answer_shape` process on a non-show turn about an island. Only start_over starts at block 1.
        func walkThrough(_ kind: JevAnswers.TurnKind?) -> TurnPlan? {
            let control = choice(answers?.controlKind)
            let startOver = control == .startOver
            let walk: Walk?
            switch kind {
            case .control:
                guard control == .resume || control == .next || startOver else { return nil }
                if let surface = islandTarget {
                    let saved = board.walks.walk(root: Address(surface: surface), for: person)
                    if control == .next, saved != nil { return nil }
                    walk = islandWalk(over: surface)
                } else if let saved = controlledWalk, control != .next, !isWhiteboard(saved.root) {
                    walk = saved
                } else {
                    return nil
                }
            case .respond, .show, nil:
                if answers?.wantsWalk != nil { return askedWalk() }
                guard kind != .show, answers?.turnKind?.value != .show, choice(answers?.answerShape) == .process,
                      let surface = islandTarget else { return nil }
                walk = islandWalk(over: surface)
            default:
                return nil
            }
            guard let walk else { return nil }
            return narrated(walk, startOver: startOver)
        }

        /// Read from `wants_walk`, never `answer_shape`. A walk asked for with no matching island is explained fresh.
        func askedWalk() -> TurnPlan? {
            if let anchor = turn.anchors.first(where: { !isWhiteboard($0) }), let walk = islandWalk(over: anchor.surface) {
                return narrated(walk, startOver: false)
            }
            if let subject = answers?.walkSubject, subject.confidence >= t.walkSubjectCut,
               (answers?.subjectOnBoard ?? 0) >= t.subjectOnBoardCut,
               let place = board.place(key: subject.value), place.kind == .island, !isWhiteboard(place.address),
               let walk = islandWalk(over: place.address.surface) {
                return narrated(walk, startOver: false)
            }
            // A deep run's map on the sketch plays its own steps, unless the person selected another drawing.
            let namedOnSketch = turn.anchors.first(where: { isWhiteboard($0) && $0.part != nil })
                ?? answers?.walkSubject.flatMap { board.place(key: $0.value)?.address }
            if let plan = deepSketchWalkPlan(by: "words", named: namedOnSketch) { return plan }
            // A selected whiteboard element, or `walk_subject` naming a drawing at its cut, walks
            // that drawing.
            if let selected = turn.anchors.first(where: { isWhiteboard($0) && $0.part != nil }),
               let walked = walkDrawing(selected) {
                return walked
            }
            if let subject = answers?.walkSubject, subject.confidence >= t.walkSubjectCut,
               (answers?.subjectOnBoard ?? 0) >= t.subjectOnBoardCut,
               let drawing = drawingNamed(board.place(key: subject.value)?.address),
               let walked = walkDrawing(drawing) {
                return walked
            }
            let maps = changeMapIslands
            if maps.count == 1, turn.anchors.isEmpty, let subject = answers?.walkSubject,
               subject.confidence >= t.walkSubjectCut, board.place(key: subject.value)?.address.surface == maps[0] {
                return changeMapWalk(maps[0])
            }
            // Architecture pack: with nothing to walk, open the pack at full depth instead of a fresh drawing.
            if let mapped = codebasePackPlan() { return mapped }
            return walkOrExplainFresh()
        }

        /// A new island when the person named one, else a whiteboard drawing with its walk. A pack that owns the picture decides first.
        func explainFresh() -> TurnPlan {
            if let owned = packOwnsFreshPicture() { return owned }
            let placed = placeRanking
            if placed.evidence == .namedPlace, placed.taken?.isIsland == true {
                return placedAnswer(placed) { process() }
            }
            return process()
        }

        func narrated(_ walk: Walk, startOver: Bool) -> TurnPlan {
            // A change map is walked card by card with its own notes.
            if ChangeMapAction.isChangeMap(walk.root.surface) {
                return startOver ? plan(.answer, pieces: [], budget: .none,
                                        actions: [.changeMap(.walk(walk.root.surface))])
                    : changeMapWalk(walk.root.surface)
            }
            var walk = walk
            walk.autoplay = true
            let index = startOver ? 0 : (walk.cursor ?? -1) + 1
            guard walk.steps.indices.contains(index) else {
                // Every block was heard: the voice says the walk is over.
                return plan(.answer, pieces: [voice(about: walk.root)], budget: .walk, walk: walk)
            }
            let move: WalkControl = startOver ? .goto(0) : walk.isPaused ? .resume : .next
            let first = walk.steps[index]
            return plan(.control(move, root: walk.root), pieces: [voice(about: first)], budget: .walk,
                        actions: [.show(first)], walk: walk)
        }

        // MARK: Work

        /// New work that is a question is answered now on an island while the agent goes deeper.
        func questionAnsweredNow() -> TurnPlan? {
            guard (answers?.taskAction?.value ?? .new) == .new,
                  let changes = answers?.changesProject, changes < t.changesProjectCut else { return nil }
            let line = "[canvas island-plan] question work changes_project=\(String(format: "%.2f", changes))"
                + " cut=\(t.changesProjectCut)"
            guard var made = answerNowGoDeeper() else {
                Trace.line(line + " answer_now=no reason=no island to answer on")
                return nil
            }
            made.planNotes.append(line + " answer_now=yes deeper=yes")
            return made
        }

        func dispatch(brief: String? = nil, earlier: String? = nil) -> TurnPlan {
            var ref = newRequest(brief: brief ?? earlier)
            ref.earlier = earlier
            ref.usesNotepad = wordsUseNotepad
            ref.notepadOutput = wordsNameNotepadAsOutput
            return plan(.work(ref), pieces: [], budget: .none, actions: [.dispatch(ref)])
        }

        func newRequest(brief: String?, unclear: Bool = false) -> TaskRef {
            TaskRef(task: nil, action: .new, brief: brief, unclear: unclear,
                    detailedBrief: answers?.detailedBrief, taskSpecified: answers?.taskSpecified)
        }

        /// Work with an unstated task sends nothing and takes one step: see `askForTask`.
        func unclearWork(usesSubject: Bool = true, opensEmpty: Bool = false, subjectSends: Bool? = nil) -> TurnPlan {
            var held: String?
            if case let .askTask(brief) = board.pendingOffer?.kind { held = brief }
            if opensEmpty {
                var opened = askForTask(held, opensEmpty: true)
                opened.briefDecision = "brief opens empty: content comes next"
                return opened
            }
            // The request goes with the subject only when the words point at it.
            if usesSubject, held == nil, turn.source != .click,
               let subject = workSubject(topic: subjectSends == nil) {
                let brief = "\(turn.text)\n\n\(subject.brief)"
                let decision = "brief subject from=\(subject.from) task_specified="
                    + (answers?.taskSpecified.map { String(format: "%.2f", $0) } ?? "unanswered")
                if subjectSends ?? (wordsUseNotepad || TaskEvent.pointsBack(turn.text)) {
                    var sent = dispatch(brief: brief)
                    sent.briefDecision = decision
                    return sent
                }
                var opened = askForTask(brief)
                opened.briefDecision = decision + " words_point=false"
                return opened
            }
            return askForTask(held)
        }

        /// One step per unclear request: a spoken turn hears "What should the agent do?"; any other turn gets the brief card.
        func askForTask(_ brief: String?, opensEmpty: Bool = false) -> TurnPlan {
            if turn.source == .speech {
                return said(Line.askTask, offer: Offer(asked: Line.askTask, kind: .askTask(brief: brief ?? turn.text)))
            }
            var ref = newRequest(brief: brief, unclear: true)
            ref.opensEmpty = opensEmpty
            return plan(.work(ref), pieces: [], budget: .none, actions: [.dispatch(ref)])
        }

        /// Notepad (only when named), the place Jev named, then the conversation topic. `nil`: Canvas asks what to look into.
        func workSubject(topic: Bool) -> (brief: String, from: String)? {
            if wordsUseNotepad, let notepad = board.notepad {
                return ("The subject is what the board's notepad holds:\n" + String(notepad.prefix(1500)), "notepad")
            }
            let walked = answers?.walkSubject.flatMap { subject in
                subject.confidence >= t.walkSubjectCut ? board.place(key: subject.value)?.address : nil
            }
            let named: [(Address?, String)] = [(thingOnBoard, "thing_on_board"), (walked, "walk_subject"),
                                               (jevTarget, "target")]
            for case let (address?, from) in named where !isWhiteboard(address) || address.part != nil {
                let place = board.places.first { $0.address == address }
                    ?? board.places.first { $0.address.surface == address.surface && $0.kind == .island }
                let label = place?.label ?? address.surface
                var brief = "The subject is \(label) on the board (\(address.optionKey))."
                if let project = board.previewProjects[address.surface] {
                    brief += " Its project folder is \(project)."
                }
                return (brief, from)
            }
            // A topic that only asks for an agent names no subject.
            if topic, let topic = board.topic?.trimmingCharacters(in: .whitespacesAndNewlines), !topic.isEmpty,
               !Words.asksToSendEarlierRequest(topic), TaskEvent.pointsBack(turn.text) {
                return ("The subject is the one said earlier: \(topic)", "topic")
            }
            return nil
        }

        // MARK: Document

        /// The staging opens px0 for the file, or for the folder's changes.
        func openCode(_ look: CodeLook) -> TurnPlan {
            let said: String
            switch look {
            case let .file(path): said = "Opening \((path as NSString).lastPathComponent)."
            case .changes: said = "Opening the changes."
            }
            return plan(.show(look.address), pieces: [line(said)], placement: .none, budget: .none,
                        actions: [.show(look.address)])
        }

        /// Code by meaning: the preview's entry file, else the first project file retrieval found, else a lookup. Only when Jev ties the turn to the board.
        func codeBySubject() -> TurnPlan? {
            guard let code = board.subjectCode, let answers else { return nil }
            let source = answers.answerSource.flatMap { $0.confidence >= t.choiceConfidenceFloor ? $0.value : nil }
            if source == .model { return nil }
            let walked = answers.walkSubject.flatMap { subject in
                subject.confidence >= t.walkSubjectCut ? board.place(key: subject.value)?.address : nil
            }
            let named = [thingOnBoard, walked, jevTarget].compactMap { $0?.surface }
            let namesCodeOnBoard = named.contains {
                code.previewFiles[$0] != nil || $0 == Address.fileSurface || $0.contains("px0:")
            }
            guard source == .context || namesCodeOnBoard else { return nil }
            // A hint for code lookups only.
            for surface in named + [board.previewSelection?.islandID, board.islandInView].compactMap({ $0 }) {
                if let file = code.previewFiles[surface] { return inferredCode(file) }
            }
            // A held diff owns code questions about its source; no second lookup.
            if let source = heldSource(), source.record.isCode {
                guard let kind = choice(answers.turnKind), [.respond, .show].contains(kind),
                      (answers.requestIntelligible ?? 1) >= t.requestIntelligible,
                      choice(answers.controlKind).map({ $0 == .none }) ?? true else { return nil }
                if let held = board.skillIsland,
                   PresentationSkill.normalisedID(held.skill) == PresentationSkill.normalisedID(source.skill.id),
                   var shown = sourceUnitPlan(source.record, held: held,
                                              locators: source.record.locatorUnits(in: turn.text)) {
                    shown.planNotes.append("code look by subject owner=held-source fallback_lookup=skipped")
                    return shown
                }
                return nil
            }
            if let place = thingOnBoard, code.previewFiles[place.surface] == nil { return nil }
            if let file = code.retrieved.first { return inferredCode(file) }
            let request = heardWords
            return dispatch(brief: "\(request)\n\n\(CodeLook.findFilesBrief)")
        }

        func inferredCode(_ file: String) -> TurnPlan {
            var opened = openCode(.file(file))
            opened.pick = ShowPick(.weak, "file inferred from the subject")
            return opened
        }

        // MARK: Change map

        /// The one owner of the change map plan: on the board it is walked at `wants_walk`, else shown;
        /// otherwise it is built (a ready map is placed by the build). `nil` only with no pull request.
        func mapPlan(_ ref: PullRequestRef? = nil) -> TurnPlan? {
            guard let pr = ref ?? board.pullRequest?.ref else { return nil }
            let skillID = board.skillIsland.map({ PresentationSkill.normalisedID($0.skill) })
                ?? PresentationSkillRegistry.shared.skill(presenting: pr).map({ PresentationSkill.normalisedID($0.id) })
            // A skill's binding only narrows the actions; no binding allows them all.
            let binding = skillID.flatMap { PresentationSkillRegistry.shared.skill($0)?.presentation.map }
            let walk = (binding?.actions.contains("walk") ?? true) && (answers?.wantsWalk ?? 0) >= t.wantsWalkCut
            var made: TurnPlan
            let action: String
            if let island = board.pullRequest?.mapOnBoard {
                made = walk ? changeMapWalk(island) : show(Address(surface: island))
                action = walk ? "walk" : "show"
            } else {
                made = plan(.answer, pieces: [voice()], budget: .oneAcknowledgingLine,
                            actions: [.changeMap(.build(pr, walk: walk))])
                action = "build"
            }
            made.planNotes.append("[canvas island-plan] change map skill=\(skillID ?? "none")"
                                  + " section=\(binding?.section ?? "none") pr=\(pr.shortName) action=\(action)"
                                  + String(format: " wants_walk=%.2f cut=%.2f", answers?.wantsWalk ?? 0, t.wantsWalkCut))
            return made
        }

        /// Ready but unshown material picked by Jev's `thing_on_board` or `target` is placed. No words are read.
        func readyMaterial() -> TurnPlan? {
            guard turn.source != .click, !board.ready.isEmpty else { return nil }
            if let kind = choice(answers?.turnKind), [.noise, .control, .edit, .document].contains(kind) { return nil }
            guard let item = [answers?.thingOnBoard, answers?.target].lazy
                    .compactMap({ self.choice($0).flatMap { self.board.readyItem(key: $0) } }).first else { return nil }
            var made: TurnPlan
            switch item.kind {
            case .map:
                guard let placed = mapPlan() else { return nil }
                made = placed
            case .opening:
                guard let opened = codeChangePlan(inGuessBand: true) else { return nil }
                made = opened
            case .deepDive:
                guard let surface = item.surface else { return nil }
                made = show(Address(surface: surface))
            }
            made.planNotes.append("[canvas island-plan] ready material picked=\(item.key) by=jev")
            return made
        }

        /// On the PR pack, a ready map at `codeMapFirstCut` is shown before the held offer and pack
        /// follow-ups.
        func codeMapFirst() -> TurnPlan? {
            guard turn.source != .click, let answers,
                  let ready = board.ready.first(where: { $0.kind == .map }) else { return nil }
            func f(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "unanswered" }
            let pack = pullRequestPack
            let skillShares = answers.probabilities[JevAnswers.Key.skill.rawValue] ?? [:]
            let skillShare = pack.flatMap { id in
                skillShares.first { PresentationSkill.normalisedID($0.key) == id }?.value
            }
            let targetShare = answers.probabilities[JevAnswers.Key.target.rawValue]?[ready.key]
            let skillRead = answers.skill.map { "\(PresentationSkill.normalisedID($0.value))@\(f($0.confidence))" }
            var line = "[canvas island-plan] code map first:"
                + " skill=\(skillRead ?? "unanswered")"
                + " p_pack=\(pack ?? "none")@\(f(skillShare)) skill_floor=\(f(PresentationSkill.confidenceFloor))"
                + " target=\(ready.key)@\(f(targetShare)) cut=\(f(t.codeMapFirstCut))"
            func declined(_ reason: String) -> TurnPlan? {
                Trace.line(line + " won=no reason=\(reason)")
                return nil
            }
            if let kind = choice(answers.turnKind), [.noise, .control, .edit, .document].contains(kind) {
                return declined("turn_kind=\(kind.rawValue)")
            }
            guard let pack, skillPick == pack else { return declined("skill_not_pr_pack") }
            guard let targetShare else { return declined("target_unanswered") }
            guard targetShare >= t.codeMapFirstCut else { return declined("target_below_cut") }
            guard var made = mapPlan() else { return declined("no_pull_request") }
            line += " won=yes reason=ready_map_on_pr_pack"
            made.planNotes.append(line)
            return made
        }

        var changeMapIslands: [SurfaceID] {
            var surfaces: [SurfaceID] = []
            for place in board.places where place.kind == .island {
                let surface = place.address.surface
                if ChangeMapAction.isChangeMap(surface), !surfaces.contains(surface) { surfaces.append(surface) }
            }
            return surfaces
        }

        var changeMapCardInView: Address? {
            if let walk = board.lastShownWalk(for: person), ChangeMapAction.isChangeMap(walk.root.surface),
               let card = walk.current {
                return card
            }
            return changeMapIslands.lazy.compactMap { map in
                board.walks.walk(root: Address(surface: map), for: self.person)?.current
            }.first
        }

        /// A paused walk resumes; any other starts from the gist.
        func changeMapWalk(_ map: SurfaceID) -> TurnPlan {
            let root = Address(surface: map)
            if let saved = board.walks.walk(root: root, for: person), saved.isPaused,
               saved.steps.indices.contains((saved.pausedAt ?? -1) + 1) {
                return plan(.control(.resume, root: root), pieces: [], budget: .none)
            }
            // One line from the skill's map status, no fixed line.
            return plan(.answer, pieces: [voice()], budget: .oneAcknowledgingLine, actions: [.changeMap(.walk(map))])
        }

        /// Focuses the notepad on screen, else makes a new `note`. The staging finds a hidden one rather than making a second.
        func startOrFocusNotepad() -> TurnPlan {
            if let existing = board.editables.first(where: { Notepad.isNotepad(kindID: $0.kindID, title: $0.title) }) {
                return plan(.focusDocument(existing.surface), pieces: [line(Line.onDocument(Notepad.spokenName))],
                            placement: .none, budget: .none)
            }
            return plan(.createDocument(DocumentKind.note.id), pieces: [line(Line.starting(Notepad.spokenName))],
                        placement: .none, budget: .none)
        }

        // MARK: Edit

        /// Jev's `edit_mode` alone says dictate or instruct.
        func edit() -> TurnPlan {
            // With no editable document, the caret on an island keeps the island path.
            guard let target = documentEditTarget else { return islandEdit() }
            if let caret = board.caret, !board.editables.contains(where: { $0.surface == caret.surface }),
               board.writingFocus == nil {
                return islandEdit()
            }
            guard let mode = choice(answers?.editMode) else {
                return said(Line.addOrChange)
            }
            let blocks = target.blocks
            func onTarget(_ address: Address?) -> Address? {
                guard let address, address.surface == target.surface, let part = address.part,
                      blocks.contains(where: { $0.key == part }) else { return nil }
                return address
            }
            func at(_ key: String) -> Address { Address(surface: target.surface, part: key) }
            // 1. The highlight's block: what the person selected.
            if let highlight = onTarget(board.highlight) { return editPlan(highlight, mode: mode, words: heardWords) }
            // 2. A part the person named; it beats a stale caret.
            if let named = target.blocks.first(where: {
                documentEditText.contains(Self.section($0.label).lowercased())
                    && !Self.section($0.label).isEmpty
            }) ?? namedPart(in: target) {
                return editPlan(at(named.key), mode: mode, words: heardWords, section: Self.section(named.label))
            }
            let lastEdited = target.lastEdited.flatMap { last in blocks.contains { $0.key == last } ? last : nil }
            // 3. An instruction with no part named is about the block edited last, before a stale caret. Dictated "it" is content.
            if mode == .instruct, let last = lastEdited {
                return editPlan(at(last), mode: mode, words: heardWords)
            }
            // 4. The caret's block.
            if let caret = onTarget(board.caret) { return editPlan(caret, mode: mode, words: heardWords) }
            // 5. No part named: the block edited last.
            if (answers?.namesPart ?? 0) < PlaceWalk.namesPartCut, let last = lastEdited {
                return editPlan(at(last), mode: mode, words: heardWords)
            }
            // 6. Jev weighed two or more parts: ask between the top two.
            let weights = answers?.probabilities[JevAnswers.Key.whichPart.rawValue] ?? [:]
            let weighted = blocks.compactMap { block in weights[block.key].map { (block, $0) } }
                .enumerated()
                .sorted { $0.element.1 != $1.element.1 ? $0.element.1 > $1.element.1 : $0.offset < $1.offset }
                .map(\.element.0)
            if weighted.count >= 2 {
                let options = Array(weighted.prefix(2))
                let asked = "\(Self.section(options[0].label)) or \(Self.section(options[1].label))?"
                return said(asked, offer: Offer(asked: asked, kind: .choosePart(surface: target.surface, options: options,
                                                                                 words: heardWords, mode: mode)))
            }
            // 7. A document with one body block has one place to write.
            if blocks.count == 1 { return editPlan(at(blocks[0].key), mode: mode, words: heardWords) }
            // 8. Nothing tells where.
            let options = Array(blocks.prefix(2))
            if options.count == 2 {
                let asked = "Should I put that in \(Self.section(options[0].label)) or \(Self.section(options[1].label))?"
                return said(asked, offer: Offer(asked: asked, kind: .choosePart(surface: target.surface,
                    options: options, words: heardWords, mode: mode)))
            }
            return said("Which section should I change?")
        }

        /// `names_part` at its cut and `which_part` at `editPartConfidence`.
        func namedPart(in target: BoardState.EditableSurface) -> JevAnswers.Option? {
            guard let names = answers?.namesPart, names >= PlaceWalk.namesPartCut,
                  let part = answers?.whichPart, part.confidence >= t.editPartConfidence else { return nil }
            return target.blocks.first { $0.key == part.value }
        }

        /// Canvas speaks a fixed line at once and never waits on the composer.
        func editPlan(_ address: Address, mode: EditMode, words: String, section: String? = nil) -> TurnPlan {
            let text: String
            switch mode {
            case .dictate: text = section.map(Line.addingTo) ?? Line.adding
            case .instruct: text = Line.updating
            }
            var edit = plan(.edit(address, mode), pieces: [line(text)], placement: .none, budget: .none,
                            actions: [.amend(address)])
            // Only an instruction carries the selected text.
            if mode == .instruct, let highlight = board.highlight, highlight == address,
               let selected = board.highlightText, !selected.isEmpty {
                edit.editWords = selected + "\u{1F}" + words
            } else {
                edit.editWords = words
            }
            // The person's words win; else Jev's `block_shape` only on new content or a structure instruction. Tone/length edits keep the shape.
            let jevShape = mode == .dictate || Self.mayChangeShape(words)
                ? choice(answers?.blockShape).flatMap { $0 == .keep ? nil : $0 } : nil
            edit.blockShape = Self.spokenShape(words) ?? jevShape
            return edit
        }

        /// English only.
        static func mayChangeShape(_ text: String) -> Bool {
            let words = Decide.spaced(text)
            return [" add ", " include ", " append ", " insert ",
                    " structure ", " restructure ", " reorganize ", " organize ", " format ", " reformat ",
                    " lay out ", " layout ", " break down ", " break it ", " break this ", " break that ",
                    " split ", " compare ", " columns ", " rows ", " table ", " list ", " bullets ",
                    " steps ", " paragraph ", " group "].contains(where: words.contains)
        }

        /// English only; Jev's `block_shape` covers the rest.
        static func spokenShape(_ text: String) -> JevAnswers.BlockShape? {
            let words = Decide.spaced(text)
            let names: [(JevAnswers.BlockShape, [String])] = [
                (.steps, ["numbered list", "numbered steps", "numbered", "steps"]),
                (.table, ["table"]),
                (.list, ["bulleted list", "bullet list", "bullet points", "bullets", "list"]),
                (.paragraph, ["paragraph", "prose"]),
            ]
            let leads = ["as a", "as an", "as", "into a", "into", "in a", "make it a", "make this a", "make that a"]
            for (shape, shapeNames) in names {
                for name in shapeNames where leads.contains(where: { words.contains(" \($0) \(name) ") }) {
                    return shape
                }
            }
            return nil
        }

        /// The highlight's or caret's document with images, else the edit target's, else the only one on screen with images.
        var imageDocument: BoardState.EditableSurface? {
            let pointed = [board.highlight, board.caret].compactMap { $0?.surface }
                .compactMap { surface in board.editables.first { $0.surface == surface } }
            if let found = (pointed + [documentEditTarget].compactMap { $0 }).first(where: { !$0.imageBlocks.isEmpty }) {
                return found
            }
            let withImages = board.editables.filter { !$0.imageBlocks.isEmpty }
            return withImages.count == 1 ? withImages[0] : nil
        }

        func removeImagePlan(from target: BoardState.EditableSurface) -> TurnPlan? {
            guard !target.imageBlocks.isEmpty else { return nil }
            let pointed = [board.highlight, board.caret].compactMap { $0 }
                .first { $0.surface == target.surface && target.imageBlocks.contains($0.part ?? "") }?.part
            let lastEdited = target.lastEdited.flatMap { target.imageBlocks.contains($0) ? $0 : nil }
            guard let image = pointed ?? lastEdited ?? target.imageBlocks.last else { return nil }
            return plan(.undo(Address(surface: target.surface, part: image)),
                        pieces: [line(Line.removedImage)], budget: .none)
        }

        static func section(_ label: String) -> String {
            let name = label.split(separator: ":", maxSplits: 1).first.map(String.init) ?? label
            return name.trimmingCharacters(in: .whitespaces)
        }

        /// The caret on a block of an island that is not an editable document.
        func islandEdit() -> TurnPlan {
            guard let address = board.caret ?? target else { return respond() }
            switch choice(answers?.editMode) {
            case .dictate:
                // The person's own words: no voice-model call.
                return plan(.edit(address, .dictate), pieces: [], placement: .amend(address), budget: .none,
                            actions: [.amend(address)])
            case .instruct:
                return plan(.edit(address, .instruct), pieces: [voice(about: address)], placement: .amend(address),
                            budget: .oneAcknowledgingLine, actions: [.amend(address)])
            case nil:
                return said(Line.addOrChange)
            }
        }

        // MARK: Show

        func show(_ named: Address? = nil) -> TurnPlan {
            guard let address = named ?? target else {
                // Nothing to move to: the voice claims no move.
                return plan(.answer, pieces: [voice()], budget: .short)
            }
            let walks = board.walks.walks(for: person)
            if let index = walks.lastIndex(where: { $0.steps.contains(address) }),
               let step = walks[index].steps.firstIndex(of: address) {
                return self.step(.goto(step), on: walks[index])
            }
            return plan(.show(address), pieces: [voice(about: address)], budget: .short, actions: [.show(address)])
        }

        // MARK: Respond

        /// A specified backend request with missing evidence is dispatched earlier in `rules()`.
        func respond() -> TurnPlan {
            let gate = coverageGate
            let source = answerSourceRead
            // The pack's deep work is attached once, after `decide()`.
            var plan = withCombinedDiagram(respondPlan(gate, source: source))
            plan.twoWayDecision = twoWayLine(plan, gate: gate, source: source)
            if let cover = boardCover { plan.planNotes.insert(coverNote(cover), at: 0) }
            plan.placementPick = placementPick(for: plan)
            let action = plan.voiceBudget == .answerAndCheck ? "lookup" : "answer"
            if let source {
                plan.coverageDecision = source.traceLine(action: action)
            } else if let gate {
                plan.coverageDecision = gate.traceLine(action: action)
            }
            return plan
        }

        // MARK: Where the answer comes from

        struct AnswerSourceRead {
            let source: JevAnswers.Choice<JevAnswers.AnswerSource>
            let answerInContext: Double?
            let cut: Double
            let blocked: String?

            /// `nil`: `context` with `answer_in_context` unanswered leaves it to the coverage gate.
            var needsLookup: Bool? {
                switch source.value {
                case .model: return false
                case .outside: return true
                case .context: return answerInContext.map { $0 < cut }
                }
            }

            func traceLine(action: String) -> String {
                "answer_source=\(source.value.rawValue)@\((source.confidence * 100).rounded() / 100)"
                    + " answer_in_context=\(answerInContext.map { "\(($0 * 100).rounded() / 100)" } ?? "unanswered")"
                    + " cut=\(cut)" + (blocked.map { " blocked=\($0)" } ?? "") + " action=\(action)"
            }
        }

        /// `nil` when Jev did not answer, or answered `context` with no `answer_in_context`.
        var answerSourceRead: AnswerSourceRead? {
            guard let answers, let source = answers.answerSource, source.confidence >= t.choiceConfidenceFloor,
                  turn.source != .click, !onlyAcknowledges else { return nil }
            let read = AnswerSourceRead(source: source, answerInContext: answers.answerInContext,
                                        cut: t.answerInContextCut, blocked: sourceLookupBlocked)
            return read.needsLookup == nil ? nil : read
        }

        /// The coverage gate's blocks less the board remark: wanting to see something not on the board still looks it up.
        var sourceLookupBlocked: String? {
            if let intelligible = answers?.requestIntelligible, intelligible < t.requestIntelligible {
                return "unintelligible"
            }
            if choice(answers?.openTask) != nil, answers?.taskAction?.value != .new { return "running_task" }
            let words = Decide.normalised(turn.text)
            if !words.isEmpty, board.openTasks.contains(where: { Decide.normalised($0.brief) == words }) {
                return "running_task"
            }
            return nil
        }

        // MARK: Coverage gate

        /// What the coverage gate read on a respond turn.
        struct CoverageGate {
            let coverage: JevAnswers.Choice<JevAnswers.Coverage>
            let answerInContext: Double?
            let cut: Double
            let aboutProject: String?
            let blocked: String?

            /// Insufficient, or partial/complete with `answer_in_context` below its cut, on a turn about this project.
            var fallsShort: Bool {
                guard aboutProject != nil else { return false }
                switch coverage.value {
                case .insufficient: return true
                case .partial, .complete: return answerInContext.map { $0 < cut } ?? false
                }
            }

            func traceLine(action: String) -> String {
                if fallsShort, let blocked, blocked.hasPrefix("board_remark") {
                    return "skipped: board remark" + blocked.dropFirst("board_remark".count) + " action=\(action)"
                }
                return "coverage=\(coverage.value.rawValue)@\((coverage.confidence * 100).rounded() / 100)"
                    + " answer_in_context=\(answerInContext.map { "\(($0 * 100).rounded() / 100)" } ?? "unanswered")"
                    + " cut=\(cut) about_project=\(aboutProject ?? "no")"
                    + (blocked.map { " blocked=\($0)" } ?? "") + " action=\(action)"
            }
        }

        /// Read on the pass after a recall too. `nil` on a click or a pure acknowledgement.
        var coverageGate: CoverageGate? {
            guard let answers, let coverage = answers.contextCoverage,
                  turn.source != .click, !onlyAcknowledges else { return nil }
            return CoverageGate(coverage: coverage, answerInContext: answers.answerInContext,
                                cut: t.answerInContextCut, aboutProject: aboutProject, blocked: lookupBlocked)
        }

        /// `needs_board_memory` or `subject_on_board` at its cut.
        var aboutProject: String? {
            if let memory = answers?.needsBoardMemory, memory >= t.needsBoardMemory {
                return "needs_board_memory=\((memory * 100).rounded() / 100)"
            }
            if let subject = answers?.subjectOnBoard, subject >= t.subjectOnBoardCut {
                return "subject_on_board=\((subject * 100).rounded() / 100)"
            }
            return nil
        }

        /// An unintelligible request, or a running task this turn is about.
        var lookupBlocked: String? {
            if let intelligible = answers?.requestIntelligible, intelligible < t.requestIntelligible {
                return "unintelligible"
            }
            // A remark about the board is answered or shown, never looked up.
            if let remark = boardRemark { return remark }
            if choice(answers?.openTask) != nil, answers?.taskAction?.value != .new { return "running_task" }
            let words = Decide.normalised(turn.text)
            if !words.isEmpty, board.openTasks.contains(where: { Decide.normalised($0.brief) == words }) {
                return "running_task"
            }
            return nil
        }

        /// Jev's purpose `see_thing` or `find_on_board` on top or at 0.4 or more.
        var boardRemark: String? {
            guard let answers else { return nil }
            let shares = answers.probabilities[JevAnswers.Key.purpose.rawValue] ?? [:]
            let see = shares[JevAnswers.Purpose.seeThing.rawValue] ?? 0
            let find = shares[JevAnswers.Purpose.findOnBoard.rawValue] ?? 0
            let top = answers.purpose?.value
            guard top == .seeThing || top == .findOnBoard || see >= 0.4 || find >= 0.4 else { return nil }
            return "board_remark see_thing=\((see * 100).rounded() / 100) find_on_board=\((find * 100).rounded() / 100)"
        }

        /// A walk on a new island Jev reads as uncovered is looked up first: one lookup per
        /// subject.
        var walkLookupSubject: String {
            board.pullRequest?.ref.shortName ?? board.documentInPlay ?? board.codebaseInPlay ?? "board"
        }

        func lookUpBeforeWalk(_ walked: TurnPlan) -> TurnPlan? {
            guard walked.skillSection?.walksLoop == true, walked.placement == .newIsland,
                  walked.skillSection?.continues != true, turn.source != .click,
                  grounding == .uncovered, answers?.contextCoverage != nil
            else { return nil }
            let subject = walkLookupSubject
            let island = walked.skillSection?.island ?? "none"
            // One lookup per subject: a follow-up while it is out is answered from the board; no second agent.
            if board.walkLookupsWorking.contains(subject) {
                var made = plan(.answer, pieces: [voice()], budget: .answerAndCheck)
                made.planNotes = walked.planNotes + ["[canvas turn-plan] walk replaced by answer"
                    + " island=\(island) subject=\(subject) reason=lookup already in flight"]
                return made
            }
            var made = plan(.answer, pieces: [voice()], budget: .answerAndCheck,
                            actions: [.dispatch(TaskRef(task: nil, action: .new))])
            made.walkLookup = subject
            made.planNotes = walked.planNotes + ["[canvas turn-plan] walk replaced by lookup"
                + " island=\(island) subject=\(subject) reason=uncovered on a new island"]
            return made
        }

        func respondPlan(_ gate: CoverageGate?, source: AnswerSourceRead?) -> TurnPlan {
            // A question a visual Bicycle made already answers is shown there; a named whiteboard
            // is always drawn on.
            if let cover = boardCover, cover.visual {
                return plan(.answer, pieces: [voice(about: cover.place)], budget: .gistAndNudge,
                            actions: [.show(cover.place)])
            }
            // A named whiteboard is drawn on before the lookup checks; the place layer reads
            // `named_place`.
            let placed = placeRanking
            if placed.evidence == .namedPlace, placed.taken == .whiteboard {
                return placedAnswer(placed) { whiteboard(target: nil) }
            }
            // A code-change question is written now from what was read, with the skill's recipe.
            if let changed = codeChangePlan() { return changed }
            // A question about the source in play is read from the source: the read pack opens before any lookup.
            if picksDocumentPack, let opened = ideaPackPlan() { return opened }
            // Architecture pack: a question about the codebase is answered from the repo before any lookup.
            if let mapped = codebasePackPlan() { return mapped }
            // A pack that teaches an idea opens its island at Jev's depth; a short context is filled by the agent later.
            if let opened = ideaPackPlan() { return opened }
            // The place layer decides; only unplaced answers use the combined scores.
            return placedAnswer(placed) { preferVisual(combinedDefault(gate, source: source)) }
        }

        /// A label matches when shared words reach `t.boardSubjectMatch` of the shorter word set, and at least two unless one side has one.
        func boardMatch() -> Address? {
            let subject = ConversationTopic.contentWords(turn.text).subtracting(Decide.requestWords)
            guard !subject.isEmpty else { return nil }
            var best: (address: Address, score: Double, shared: Int)?
            let origin = self.origin
            for place in board.places where place.kind != .control && place.address.surface != origin {
                let label = ConversationTopic.contentWords(place.label).subtracting(Decide.requestWords)
                guard !label.isEmpty else { continue }
                let shared = label.intersection(subject).count
                guard shared >= min(2, label.count, subject.count) else { continue }
                let score = Double(shared) / Double(min(label.count, subject.count))
                guard score >= t.boardSubjectMatch else { continue }
                if best == nil || score > best!.score || (score == best!.score && shared > best!.shared) {
                    best = (place.address, score, shared)
                }
            }
            return best?.address
        }

        /// Amends `amend` or makes a new island; the channel with exact text is found by capability.
        func island(amend: Address?) -> TurnPlan {
            guard let channel = channels.best(for: [.exact]) else { return voiceOnly() }
            // A change map is never amended with prose; the voice answers.
            if let amend, ChangeMapAction.isChangeMap(amend.surface) {
                return voiceOnly()
            }
            // The one owner of "may this answer go into that island?"; otherwise a new island.
            if let amend, takesAnswer(amend.surface) {
                let piece = Piece(id: Piece.id("island", amend), channel: channel.id,
                                  content: .island(request: turn.text), target: amend)
                return plan(.answer, pieces: [voice(), piece], placement: .amend(amend), budget: .oneAcknowledgingLine,
                            actions: [.amend(amend)])
            }
            let reserved = Address(surface: "answer-" + reservedID)
            let piece = Piece(id: Piece.id("island", reserved), channel: channel.id,
                              content: .island(request: turn.text), reserved: reserved)
            return plan(.answer, pieces: [voice(), piece], placement: .newIsland, budget: .gistAndNudge,
                        actions: [.openIsland(reserved)])
        }

        /// `together`: no place named and the person wants to sketch together; the voice ends on a question.
        func whiteboard(target: Address?, together: Bool = false) -> TurnPlan {
            guard let channel = channels.best(for: [.spatial]) else { return voiceOnly() }
            let reserved = Address(surface: target?.surface ?? whiteboardSurface, part: "w-" + reservedID)
            let piece = Piece(id: Piece.id(together ? "sketch" : "drawing", reserved), channel: channel.id,
                              content: .whiteboard(request: turn.text), target: target, reserved: reserved,
                              drawing: drawingMode(pointedAt: target))
            return plan(.answer, pieces: [voice(), piece], budget: .gistAndNudge, actions: [.draw(reserved)])
        }

        /// A change only when the turn points at a whiteboard element; otherwise a new drawing
        /// area.
        func drawingMode(pointedAt target: Address?) -> DrawingMode {
            for address in [target, thingOnBoard].compactMap({ $0 })
            where address.part != nil && isWhiteboard(address) {
                return .edit(address)
            }
            // The whole whiteboard on a refer-back turn means the drawing drawn last.
            for address in [target, thingOnBoard] where address?.part == nil {
                if let drawing = drawingNamed(address) { return .edit(drawing) }
            }
            return .new
        }

        /// `refers_to_drawing`, a walk, an edit, or an explanation under the visual act cut.
        var refersBackToDrawing: Bool {
            if (answers?.refersToDrawing ?? 0) >= t.choiceConfidenceFloor { return true }
            if (answers?.wantsWalk ?? 0) >= t.wantsWalkCut { return true }
            if choice(answers?.turnKind) == .edit { return true }
            return Decide.asksHowOrWhy(answers, t: t) && visualScore.band != .act
        }

        /// Jev decides. The walk score is read first, so a drawing that reaches the walk cut is
        /// walked, not redrawn.
        var asksForNewDrawing: Bool {
            guard choice(answers?.namedPlace) == .whiteboard || choice(answers?.answerShape) == .process else {
                return false
            }
            let walked = drawingWalkScore.map { $0.band != .none } ?? false
            return !walked && thingOnBoard == nil
        }

        /// A part names its drawing; the whole whiteboard names the last drawing only on a
        /// refer-back turn.
        func drawingNamed(_ address: Address?) -> Address? {
            guard let address, isWhiteboard(address) else { return nil }
            if address.part != nil { return address }
            guard refersBackToDrawing, let latest = board.latestDrawing, latest.surface == address.surface else { return nil }
            return latest
        }

        /// The selection's drawing, else `walk_subject`'s, else `target`'s, else
        /// `thing_on_board`'s.
        var namedDrawing: Address? {
            guard !asksForNewDrawing else { return nil }
            let walked = answers?.walkSubject.flatMap { subject in
                drawingWalkScore.map { $0.band != .none } == true ? board.place(key: subject.value)?.address : nil
            }
            let selected = turn.anchors.first { isWhiteboard($0) && $0.part != nil }
            for address in [selected, walked, jevTarget, thingOnBoard] {
                if let drawing = drawingNamed(address) { return drawing }
            }
            return nil
        }

        /// Walks a drawing already on the whiteboard, one step per box. `nil` without a whiteboard
        /// channel.
        func walkDrawing(_ drawing: Address) -> TurnPlan? {
            guard let spatial = channels.best(for: [.spatial]),
                  let stepwise = channels.best(for: [.stepwise]) else { return nil }
            let surface = drawing.surface
            let root = Address(surface: surface, part: "p-" + reservedID)
            let label = board.places.first { $0.isDrawing && $0.address == drawing }?.label
            let count = max(1, t.processSteps)
            let steps = (1...count).map { Address(surface: surface, part: "p-\(reservedID)-s\($0)") }
            var request = turn.text
            request += "\n\nWalk through the drawing already on the whiteboard"
                + (label.map { " (\($0))" } ?? "") + ", box by box in arrow order. Draw nothing new."
            let piece = Piece(id: Piece.id("drawing", root), channel: spatial.id,
                              content: .whiteboard(request: request), reserved: root, drawing: .walk(drawing))
            let stepPiece = Piece(id: Piece.id("steps", root), channel: stepwise.id,
                                  content: .steps(steps.map(\.optionKey)), reserved: root)
            let walk = Walk(root: root, steps: steps, label: turn.text, autoplay: true)
            var made = plan(.answer, pieces: [voice(), piece, stepPiece], budget: .oneAcknowledgingLine,
                            actions: [.draw(root)], walk: walk)
            made.combinedDecisions.append("drawing walk: \(drawing.traceName) on the whiteboard; nothing new drawn")
            return made
        }

        /// A yes to walking again after the drawing changed: the steps are rewritten from the drawing as it is now. `nil` without a whiteboard channel.
        func rewalk(_ walk: Walk) -> TurnPlan? {
            guard let spatial = channels.best(for: [.spatial]),
                  let stepwise = channels.best(for: [.stepwise]) else { return nil }
            let surface = walk.root.surface
            var request = walk.label
            request += "\n\nRun this step-by-step walk again on the drawing as it is now."
            if let edit = board.editNotes.first(where: { $0.key.surface == surface })?.value {
                request += " " + edit
            }
            request += " Write every step again from the drawing's current boxes and arrows; do not repeat the "
                + "earlier steps where the change makes them wrong."
            // A walk written for an explanation way is rewritten with that way.
            let drawing = Piece(id: Piece.id("drawing", walk.root), channel: spatial.id,
                                content: .whiteboard(request: request), reserved: walk.root,
                                drawing: .edit(Address(surface: surface)), way: walk.way)
            let steps = Piece(id: Piece.id("steps", walk.root), channel: stepwise.id,
                              content: .steps(walk.steps.map(\.optionKey)), reserved: walk.root)
            var again = walk
            again.autoplay = true
            var made = plan(.offerReply(.accept), pieces: [voice(), drawing, steps], budget: .oneAcknowledgingLine,
                            actions: [.draw(walk.root)], walk: again)
            made.explanation = walk.way.map { Explanation(main: $0, place: .whiteboard) }
            return made
        }

        /// A drawing, a step piece and a walk that always autoplays; the voice says one line.
        func process(budget: VoiceBudget? = nil) -> TurnPlan {
            // A process about a drawing already there walks it.
            if let drawing = namedDrawing, let walked = walkDrawing(drawing) { return walked }
            return explained(explainSelection(), budget: budget)
        }

        /// Includes the explain-facts call's answers once they are in.
        func explainSelection(namedWhiteboard: Bool? = nil) -> ExplainWaySelection {
            Decide.selectExplainWay(answers,
                                    namedWhiteboard: namedWhiteboard ?? (choice(answers?.namedPlace) == .whiteboard),
                                    explanationNeed: answers?.presentation?.explanationNeed, t: t)
        }

        /// The picture layer's result, carried with a sent agent as it is. A named kind rides at `namedPictureCut`. `nil` when the layer took no kind.
        func carriedPicture(_ plan: TurnPlan) -> JevAnswers.Presentation.Picture? {
            guard let layer = pictureLayer(plan), let kind = layer.taken else { return nil }
            let way = ExplainWay(rawValue: kind).flatMap { ExplainWay.mains.contains($0) ? $0 : nil }
            let named = layer.evidence == .namedPicture
            return JevAnswers.Presentation.Picture(namedKind: named ? kind : nil, namedP: named ? layer.takenShare : 0,
                                                   namedCut: t.namedPictureCut, main: plan.explanation?.main ?? way)
        }

        func pictureLayer(_ plan: TurnPlan) -> PictureRanking? {
            Decide.selectExplainWay(answers, namedWhiteboard: choice(answers?.namedPlace) == .whiteboard,
                                    explanationNeed: answers?.presentation?.explanationNeed,
                                    wantsPicture: plan.explanation != nil || passesExplainGate, t: t).picture
        }

        /// `named_format`'s table and chart belong to the picture layer. `nil` leaves the presentation as Jev answered it.
        func foldedFormat(_ layer: PictureRanking?) -> JevAnswers.NamedFormat? {
            // With no kind taken, `named_format` is left as Jev answered it.
            guard layer?.taken != nil else { return nil }
            if layer?.taken == PictureRanking.tableKey { return .table }
            if layer?.taken == ExplainWay.chart.rawValue { return .chart }
            guard let format = answers?.presentation?.namedFormat?.value, format == .table || format == .chart
            else { return nil }
            return JevAnswers.NamedFormat.none
        }

        /// Explained as a process only when the top main-way U reaches `explainWayGate` and the
        /// person asks how or why.
        var passesExplainGate: Bool {
            Decide.asksHowOrWhy(answers, t: t) && explainSelection().mainU >= t.explainWayGate
        }

        func explained(_ selection: ExplainWaySelection, budget: VoiceBudget? = nil) -> TurnPlan {
            var made = processPlan(selection.explanation)
            if let budget { made.voiceBudget = budget }
            made.explanation = selection.explanation
            made.explainDecision = selection.traceLine
            return made
        }

        func processPlan(_ explanation: Explanation?) -> TurnPlan {
            if explanation?.place == .island { return explainedIsland(explanation!) }
            guard let spatial = channels.best(for: [.spatial]),
                  let stepwise = channels.best(for: [.stepwise]) else { return island(amend: nil) }
            let surface = whiteboardSurface
            let root = Address(surface: surface, part: "p-" + reservedID)
            let steps = (1...max(1, t.processSteps)).map { Address(surface: surface, part: "p-\(reservedID)-s\($0)") }
            let drawing = Piece(id: Piece.id("drawing", root), channel: spatial.id,
                                content: .whiteboard(request: turn.text), reserved: root,
                                drawing: drawingMode(pointedAt: target), way: explanation?.main)
            let stepPiece = Piece(id: Piece.id("steps", root), channel: stepwise.id,
                                  content: .steps(steps.map(\.optionKey)), reserved: root)
            let walk = Walk(root: root, steps: steps, label: turn.text, autoplay: true)
            // The drawing writes code support as pseudocode on the whiteboard, so no code island.
            let supports = supportIslands(explanation).filter { $0.piece.way != .code }
            return plan(.answer, pieces: [voice(), drawing, stepPiece] + supports.map(\.piece),
                        budget: .oneAcknowledgingLine,
                        actions: [.draw(root)] + supports.map { .openIsland($0.reserved) }, walk: walk)
        }

        /// Supports are written into the same island by the same author call.
        func explainedIsland(_ explanation: Explanation) -> TurnPlan {
            guard let channel = channels.best(for: [.exact]) else { return voiceOnly() }
            let reserved = Address(surface: "answer-" + reservedID)
            let piece = Piece(id: Piece.id("island", reserved), channel: channel.id,
                              content: .island(request: turn.text), reserved: reserved, way: explanation.main)
            return plan(.answer, pieces: [voice(), piece], placement: .newIsland, budget: .gistAndNudge,
                        actions: [.openIsland(reserved)])
        }

        func supportIslands(_ explanation: Explanation?) -> [(piece: Piece, reserved: Address)] {
            guard let explanation, let channel = channels.best(for: [.exact]) else { return [] }
            return explanation.supports.map { way in
                let reserved = Address(surface: "answer-\(reservedID)-\(way.rawValue)")
                return (Piece(id: Piece.id("island", reserved), channel: channel.id,
                              content: .island(request: turn.text), reserved: reserved, way: way), reserved)
            }
        }
    }

    /// A process walk only when the person asks how or why: `purpose` understand_concept/follow_process, or `answer_shape` process, at the floor.
    static func asksHowOrWhy(_ answers: JevAnswers?, t: Thresholds) -> Bool {
        guard let answers else { return false }
        if let shape = answers.answerShape, shape.value == .process, shape.confidence >= t.choiceConfidenceFloor {
            return true
        }
        if let purpose = answers.purpose, purpose.confidence >= t.choiceConfidenceFloor,
           purpose.value == .understandConcept || purpose.value == .followProcess {
            return true
        }
        let shares = answers.probabilities[JevAnswers.Key.purpose.rawValue] ?? [:]
        let how = (shares[JevAnswers.Purpose.understandConcept.rawValue] ?? 0)
            + (shares[JevAnswers.Purpose.followProcess.rawValue] ?? 0)
        return how >= t.choiceConfidenceFloor
    }

    /// When Jev failed or timed out, one fixed line asks the person to say it again.
    public static func sayAgainPlan(_ turn: Turn, board: BoardState, t: Thresholds, channels: ChannelRegistry,
                                    reason: String) -> TurnPlan {
        let rules = TurnRules(turn: turn, answers: nil, board: board, t: t, channels: channels, source: .final,
                              version: 1, previous: nil)
        var made = rules.said(Line.sayAgain(typed: turn.typed))
        made.planNotes.append("[canvas jev] no answers reason=\(reason) outcome=say_again")
        return made
    }

    static func eventPlan(_ event: Event, board: BoardState = .empty, channels: ChannelRegistry) -> TurnPlan {
        switch event {
        case let .report(report, urgency):
            return reportPlan(report, urgency, channels: channels)
        case let .change(address, by, kind, urgency):
            return changePlan(address, by: by, kind, urgency, board: board, channels: channels)
        case let .alert(text, urgency):
            return alertPlan(text, urgency, channels: channels)
        case let .consent(task, effect, question, urgency, _):
            return consentPlan(task: task, effect, question: question, urgency, channels: channels)
        case let .pastedPullRequest(pr):
            return pastePlan(pr, channels: channels)
        case let .pullRequestUpdated(pr, commits):
            return pullRequestUpdatedPlan(pr, commits: commits, channels: channels)
        }
    }

    static func eventVoiceChannel(_ channels: ChannelRegistry) -> ChannelID {
        channels.best(for: [])?.id ?? StandardChannel.voice.id
    }

    /// One line at its urgency, to the person it is for, and no island.
    static func noticePlan(_ text: String, _ urgency: Urgency, to actor: Patch.Actor,
                           channels: ChannelRegistry) -> TurnPlan {
        TurnPlan(intent: .answer,
                 pieces: [Piece(id: "notice", channel: eventVoiceChannel(channels), content: .line(text),
                                urgency: urgency)],
                 placement: .none, voiceBudget: .none, grounding: .covered, source: .event, version: 1,
                 actor: actor)
    }
}

