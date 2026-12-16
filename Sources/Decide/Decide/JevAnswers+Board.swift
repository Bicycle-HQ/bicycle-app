import Foundation
import Base

// Reads Decide rules, so it stays in CanvasCore while the schema is in Base.

extension JevAnswers.QuestionContext {
    /// Every key it lists resolves back through `Decide.BoardState`.
    public init(board: Decide.BoardState, person: Patch.Actor, asksBoardMemory: Bool = false,
                afterRecall: Bool = false, browsesWeb: Bool = false) {
        let steps = board.walks.lastShown(for: person)?.steps ?? []
        var seen = Set<String>()
        let stepOptions = steps.compactMap { step -> JevAnswers.Option? in
            guard seen.insert(step.optionKey).inserted else { return nil }
            let label = board.places.first { $0.address == step }?.label ?? step.optionKey
            return JevAnswers.Option(key: step.optionKey, label: label)
        }
        // Surfaces only, each described by what it holds; report changes and findings are places too.
        let places = (Decide.PlaceWalk.surfaceOptions(board) + board.reportOptions).map { option in
            guard let item = board.ready.first(where: { item in
                item.surface.map { board.place(key: option.key)?.address == Address(surface: $0) } ?? false
            }) else { return option }
            return JevAnswers.Option(key: option.key, label: option.label + ". " + item.label)
        }
        self.init(hasPendingOffer: board.pendingOffer != nil,
                  openTasks: board.openTasks.map { task in
                      JevAnswers.Option(key: task.key, label: task.taskLabel.map { "[Task: \($0)] " + task.brief }
                                                              ?? task.brief)
                  }
                    + board.unsentBriefs.map { JevAnswers.Option(key: Decide.BoardState.briefKey($0.surface),
                                                                 label: "Brief not yet sent: \($0.title)") },
                  places: places,
                  walks: board.walks.walks(for: person).map { JevAnswers.Option(key: $0.key, label: $0.label) },
                  walkSteps: stepOptions,
                  caretActive: board.caret != nil,
                  asksBoardMemory: asksBoardMemory,
                  afterRecall: afterRecall)
        ready = board.ready.filter { $0.surface == nil }.map { JevAnswers.Option(key: $0.key, label: $0.label) }
        // The islands alone, each an option of `named_place`.
        islands = places.filter { Decide.PlaceWalk.islandSurface(key: $0.key, board: board) != nil }
        placeStep = board.placeStep != nil
        if let root = board.placeStep ?? board.partsOf {
            partOptions = Decide.PlaceWalk.partOptions(under: root, board: board)
                + Decide.PlaceWalk.undrawnLayerOptions(under: root, board: board)
        }
        // A document on screen: edit is offered without a caret.
        editableOnScreen = !board.editables.isEmpty
        if let focus = board.writingFocus,
           let document = board.editables.first(where: { $0.surface == focus }) {
            writingDocument = "\(document.kindID): \(document.title)"
        }
        documentKinds = DocumentKinds.shipped.options
        // `which_action` lists only the actions eligible on this board, the same on the pause and
        // the final call.
        let eligible = Set(Decide.eligibleActions(board: board, browsesWeb: browsesWeb))
        actionOptions = Decide.ActionCatalogue.options.filter { eligible.contains($0.key) }
        // While a loop is live, a move on it is the loop's; work options are for another subject.
        if eligible.contains("continue_loop"), let loop = Self.liveLoopName(board) {
            liveLoop = loop
            actionOptions = Decide.ActionCatalogue.liveLoopOptions(actionOptions, loop: loop)
        }
        documentHasImages = board.editables.contains { !$0.imageBlocks.isEmpty }
        // The L4 details of the what-if, source and drawing actions.
        if let example = board.islandExample, example.island == board.skillIsland?.surface {
            whatIfCases = example.record.alternatives.map {
                JevAnswers.Option(key: $0.id, label: $0.asks + ($0.change.isEmpty ? "" : " (\($0.change))"))
            }
        }
        sourceHeld = board.source != nil
        drawingOnWhiteboard = board.latestDrawing != nil
        if case let .choosePart(_, options, _, _)? = board.pendingOffer?.kind { pendingChoices = options }
        if case let .guide(question)? = board.pendingOffer?.kind, !question.options.isEmpty {
            pendingChoices = question.options
        }
        if case let .waysDeeper(_, options, _)? = board.pendingOffer?.kind { pendingChoices = options }
        if case let .agentQuestion(offer)? = board.pendingOffer?.kind { pendingChoices = offer.options }
        // Brainstorm on the board, or one-shot it.
        if case .brainstormOrOneShot? = board.pendingOffer?.kind {
            pendingChoices = Decide.TurnRules.brainstormOrOneShotOptions
        }
        // "Should I X, or Y?" names one of the two actions that collided.
        if case let .chooseAction(first, second, _)? = board.pendingOffer?.kind {
            pendingChoices = Decide.ActionCatalogue.choiceOptions(first, second)
        }
        // Diagram parity 13: "which island?" names one of the two islands.
        if case let .chooseIsland(first, second, _, _)? = board.pendingOffer?.kind {
            pendingChoices = Decide.TurnRules.islandOptions(first, second, board: board)
        }
        if partOptions.isEmpty, board.placeStep == nil, board.partsOf == nil, let target = board.editTarget {
            partOptions = target.blocks
            partsAreEditTarget = true
        }
        drawingPeriod = board.drawingPeriod
        boardTasks = board.boardTasks.map { JevAnswers.Option(key: $0.optionKey, label: $0.summary) }
        mayBeWork = board.placeStep == nil && board.caret == nil && pendingChoices.isEmpty
        pullRequest = board.pullRequest?.described
        // The presentation skill index, one line per skill.
        presentationSkills = PresentationSkillRegistry.shared.jevOptions()
        // The pack subject the board holds and its ways in, for `skill` and `pack_layer`.
        if let held = Decide.TurnRules.heldPack(board) {
            heldPack = held.described
            packLayers = held.layers
        }
        // Run 11: feedback on the explanation is asked while one is on the board.
        explanationOnBoard = board.skillIsland != nil
        // The agent run loop's questions, while it is prepared.
        if let run = board.agentRun, run.isLive {
            agentRunPreparing = true
            // Answered questions are options too, so later words that change a card answer name it.
            agentRunQuestions = run.askable.map { question in
                JevAnswers.Option(key: question.id, label: question.ask + (question.answer.map {
                    " (already answered on the card: " + $0 + ")" } ?? " (recommended: " + question.suggested + ")"))
            }
            agentRunAsked = run.askedID.flatMap(run.question).map { $0.ask + " (recommended: " + $0.suggested + ")" }
            // At Shape with nothing open, Bicycle asked whether to send the brief now.
            if run.phase == .shape, agentRunAsked == nil {
                agentRunAsked = "Should I send the brief to the agent now? (recommended: yes, send it now)"
            }
            // At Go, Bicycle asked for a one-sentence explain-back.
            if run.phase == .dispatch {
                agentRunAsked = "Say back in one sentence what this work will do, or say go to send it as it is."
            }
            loopEnoughCard = Self.loopEnoughCard(run, work: run.goal.isEmpty ? run.request : run.goal, board: board)
        }
        // The brainstorm's questions, while it is live.
        if let session = board.brainstorm, session.isLive, !agentRunPreparing {
            brainstormPreparing = true
            brainstormPhase = session.phase.rawValue
            // Answered questions are options too, so a spoken repeat of a clicked answer is recognised.
            brainstormQuestions = session.askable.filter { !$0.parked }.map { question in
                JevAnswers.Option(key: question.id, label: question.ask + (question.answer.map {
                    " (already answered on the card: " + $0 + ")" } ?? " (recommended: " + question.recommended + ")"))
            }
            if let asked = session.askedID.flatMap(session.question) {
                brainstormAsked = asked.ask + " (recommended: " + asked.recommended + ")"
                brainstormPicks = asked.options.map {
                    JevAnswers.Option(key: asked.id + "." + $0.key, label: $0.title + ($0.detail.isEmpty ? "" : ": " + $0.detail))
                }
            } else if session.phase == .why {
                brainstormAsked = session.whyAsked
            }
            if session.phase == .approaches {
                brainstormPicks = session.approaches.map {
                    JevAnswers.Option(key: $0.id, label: $0.title + ": " + $0.summary)
                }
                brainstormAsked = "Which approach should we take?"
            }
            if session.phase == .approval { brainstormAsked = "Do you approve the design doc?" }
            if session.phase == .approved {
                brainstormAsked = "Should I send the approved design to an agent run now? (recommended: yes, send it now)"
            }
            loopEnoughCard = Self.loopEnoughCard(session, work: session.saidBack.isEmpty ? session.request : session.saidBack,
                                                 board: board)
        }
        // One loop asks at a time: a prepared agent run or a live brainstorm keeps its own questions.
        if let session = board.decision, session.isLive, !agentRunPreparing, !brainstormPreparing {
            decisionPreparing = true
            decisionPhase = session.phase.rawValue
            decisionOptions = session.options.map {
                JevAnswers.Option(key: $0.id, label: $0.id + ": " + $0.title + ($0.summary.isEmpty ? "" : ". " + $0.summary))
            }
            decisionAsked = switch session.phase {
            case .criteria: "Are these the criteria that matter, in this order?"
            case .compare, .results: "Which option do you pick?"
            case .running: nil
            case .picked: "Should an agent run start from this pick?"
            case .handedOff: nil
            }
        }
    }

    /// The card `enough_to_start` reads, or `nil` when its answer cannot change the outcome.
    static func loopEnoughCard<P: LoopPack>(_ pack: P, work: String, board: Decide.BoardState) -> String? {
        if case .sendLoopBrief? = board.pendingOffer?.kind { return nil }
        guard pack.asksEnough else { return nil }
        let answered = pack.questions.filter { $0.isPersons && !$0.parked && $0.answer != nil }
        let open = pack.openQuestions
        var lines = ["The work: " + work.trimmingCharacters(in: .whitespacesAndNewlines)]
        lines.append("Answered (\(answered.count)):" + (answered.isEmpty ? " none" : ""))
        lines += answered.map { "- \($0.ask) \($0.answer ?? "")" }
        lines.append("Still open (\(open.count)):" + (open.isEmpty ? " none" : ""))
        lines += open.map { "- \($0.ask) (recommended: \($0.recommended))" }
        return lines.joined(separator: "\n")
    }

    /// The agent run, else the brainstorm, else the decision, with the opening words cut to 120 characters.
    static func liveLoopName(_ board: Decide.BoardState) -> String? {
        func named(_ kind: String, _ request: String) -> String {
            let words = request.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return "the \(kind) going on now" }
            let cut = words.count > 120 ? String(words.prefix(120)) + "…" : words
            return "the \(kind) going on now (\"\(cut)\")"
        }
        if let run = board.agentRun, run.isLive { return named("agent run", run.request) }
        if let session = board.brainstorm, session.isLive { return named("brainstorm", session.request) }
        if let session = board.decision, session.isLive { return named("decision", session.request) }
        return nil
    }
}
