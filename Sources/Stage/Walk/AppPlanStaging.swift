import Foundation
import Base
import KnowledgeBase

// Runs only what moves the view or a walk and returns the actions that ran, so the voice says it
// showed something only when the view moved.

/// One per board, so a turn's revisions are recognised.
public actor AppPlanStaging: PlanStaging {

    /// False, with nothing moved, when the address is not on the board.
    public typealias Show = @Sendable (Address) async -> Bool
    public typealias Structures = @Sendable (String) async -> [(structure: AppBoardStateProvider.Structure,
                                                               address: Address)]

    private let walks: WalkStore
    private let player: WalkPlayer?
    private let show: Show
    private let process: WhiteboardProcessIntent?
    private let structures: Structures?
    private let boardStructures: (@Sendable () async -> [(structure: AppBoardStateProvider.Structure,
                                                          address: Address)])?
    let turnWords: (@Sendable () async -> String?)?
    /// This turn's staged plans and what each ran, so a revision does not rerun what is already staged.
    private var turn: [(plan: Decide.TurnPlan, ran: [Decide.Action])] = []
    private var turnID: UUID?
    /// So a turn's later versions do not tell the board the drawing-period outcome again.
    private var drawingTold: (turn: UUID?, speech: Decide.DrawingSpeech)?
    private let board: (@Sendable @MainActor () -> BoardCanvasCoordinator?)?
    /// Before a voice pipeline installs its composer, a fallback editor keeps dictated words without cleanup.
    private var documents: EditableDocumentEditor?
    let documentDesk: DocumentDesk?
    let say: (@Sendable (String) async -> Void)?
    var drafting: (drafter: any DocumentDrafting, input: DraftInput)?
    public typealias OpenCode = @Sendable (String) async -> Bool
    private let openCode: OpenCode?
    public typealias TaskRouter = @Sendable (Decide.BoardTaskRoute, String, [String], UUID) async -> Void
    private let taskRouter: TaskRouter?
    public typealias ChangeMapRunner = @Sendable (Decide.ChangeMapAction, (any ChangeMapNarrating)?) async -> Bool
    private let changeMap: ChangeMapRunner?
    public typealias ServeRunner = @Sendable (Decide.ServeControl, SurfaceID) async -> Decide.ServeOutcome
    private let serveRunner: ServeRunner?
    public typealias GuideRunner = @Sendable (Decide.GuideAnswer) async -> Bool
    private let guideRunner: GuideRunner?
    public typealias GuideHold = @Sendable () async -> Bool
    /// Question id, item, answer. Returns whether the question was still open.
    public typealias AgentAnswerRunner = @Sendable (String, String, String) async -> Bool
    private let agentAnswer: AgentAnswerRunner?
    private let guideHoldsEdits: GuideHold?
    private var changeMapNarrator: (any ChangeMapNarrating)?
    var notepadKeeping: (keeper: any NotepadKeeping, messages: NotepadMessages)?
    /// One keeper call at a time; an exchange completing during a call runs one more call after it.
    var notepadKeeperRunning = false
    var notepadKeeperAgain = false
    private var workflowCompiler: (any WorkflowCompiling)?
    public typealias LoopWalker = @Sendable (Decide.SkillSection) async -> Bool
    private let loopWalker: LoopWalker?
    public typealias WalkStopper = @Sendable (String) async -> Void
    private let walkStopper: WalkStopper?
    public typealias NextTurnStaged = @Sendable (Decide.SkillSection?, Bool, Bool) async -> Void
    private let nextTurnStaged: NextTurnStaged?
    public typealias SkillTurnStaged = @Sendable (Decide.TurnPlan) async -> Void
    /// A skill step with its turn's id: a send's run takes it as its task id, and the step reports its outcome on it.
    public typealias StepStaged = @Sendable (Decide.TurnPlan, UUID?) async -> Void
    private let skillTurnStaged: SkillTurnStaged?
    private let agentRunStaged: StepStaged?
    /// So a turn staged twice (pause plan, then final) takes each agent run step once.
    private var agentRunApplied: [(turn: UUID, step: Decide.AgentRunStep)] = []
    private let brainstormStaged: StepStaged?
    private var brainstormApplied: [(turn: UUID, step: Decide.BrainstormStep)] = []
    private let decisionStaged: StepStaged?
    private var decisionApplied: [(turn: UUID, step: Decide.DecisionStep)] = []
    private let mockupStaged: SkillTurnStaged?
    private var mockupApplied: [UUID] = []
    private var loopWalkTurn: UUID?
    private var parkedCheckTurn: UUID?
    /// So a paused walk is resumed once per turn, staged or answered by voice alone.
    private var resumeCheckTurn: UUID?
    private let stagingBoardID: UUID?
    private var pictureNoiseTurn: UUID?

    public init(walks: WalkStore, player: WalkPlayer? = nil, process: WhiteboardProcessIntent? = nil,
                structures: Structures? = nil,
                boardStructures: (@Sendable () async -> [(structure: AppBoardStateProvider.Structure,
                                                          address: Address)])? = nil,
                turnWords: (@Sendable () async -> String?)? = nil,
                board: (@Sendable @MainActor () -> BoardCanvasCoordinator?)? = nil,
                documents: EditableDocumentEditor? = nil,
                documentDesk: DocumentDesk? = nil,
                say: (@Sendable (String) async -> Void)? = nil,
                taskRouter: TaskRouter? = nil,
                openCode: OpenCode? = nil,
                changeMap: ChangeMapRunner? = nil,
                serve: ServeRunner? = nil,
                guide: GuideRunner? = nil,
                guideHoldsEdits: GuideHold? = nil,
                agentAnswer: AgentAnswerRunner? = nil,
                loopWalker: LoopWalker? = nil,
                walkStopper: WalkStopper? = nil,
                nextTurnStaged: NextTurnStaged? = nil,
                skillTurnStaged: SkillTurnStaged? = nil,
                agentRunStaged: StepStaged? = nil,
                brainstormStaged: StepStaged? = nil,
                stagingBoardID: UUID? = nil,
                decisionStaged: StepStaged? = nil,
                mockupStaged: SkillTurnStaged? = nil,
                show: @escaping Show) {
        self.mockupStaged = mockupStaged
        self.brainstormStaged = brainstormStaged
        self.decisionStaged = decisionStaged
        self.guideRunner = guide
        self.agentAnswer = agentAnswer
        self.guideHoldsEdits = guideHoldsEdits
        self.stagingBoardID = stagingBoardID
        self.agentRunStaged = agentRunStaged
        self.skillTurnStaged = skillTurnStaged
        self.loopWalker = loopWalker
        self.walkStopper = walkStopper
        self.nextTurnStaged = nextTurnStaged
        self.changeMap = changeMap
        self.serveRunner = serve
        self.taskRouter = taskRouter
        self.openCode = openCode
        self.walks = walks
        self.player = player
        self.process = process
        self.structures = structures
        self.boardStructures = boardStructures
        self.turnWords = turnWords
        self.board = board
        self.documents = documents
        self.show = show
        self.documentDesk = documentDesk
        self.say = say
    }

    public init(boardID: UUID, registry: CanvasCoordinatorRegistry, walks: WalkStore, player: WalkPlayer? = nil,
                process: WhiteboardProcessIntent? = nil, turnWords: (@Sendable () async -> String?)? = nil,
                documents: EditableDocumentEditor? = nil, say: (@Sendable (String) async -> Void)? = nil,
                taskRouter: TaskRouter? = nil, openCode: OpenCode? = nil, changeMap: ChangeMapRunner? = nil,
                serve: ServeRunner? = nil, guide: GuideRunner? = nil, guideHoldsEdits: GuideHold? = nil,
                agentAnswer: AgentAnswerRunner? = nil, loopWalker: LoopWalker? = nil, walkStopper: WalkStopper? = nil,
                nextTurnStaged: NextTurnStaged? = nil, skillTurnStaged: SkillTurnStaged? = nil,
                agentRunStaged: StepStaged? = nil, brainstormStaged: StepStaged? = nil,
                decisionStaged: StepStaged? = nil, mockupStaged: SkillTurnStaged? = nil) {
        self.init(walks: walks, player: player, process: process, structures: { islandID in
            let island = registry.contextMirror(for: boardID)?.snapshot().objects.first { $0.id == islandID }
            guard let text = island?.island?.document?.text else { return [] }
            return AppBoardStateProvider.structureBlocks(islandID, document: text).map { ($0.structure, $0.place.address) }
        }, boardStructures: {
            let islands = registry.contextMirror(for: boardID)?.snapshot().objects
                .filter { $0.kind == .island && !$0.hidden } ?? []
            return islands.flatMap { island -> [(structure: AppBoardStateProvider.Structure, address: Address)] in
                guard let text = island.island?.document?.text else { return [] }
                return AppBoardStateProvider.structureBlocks(island.id, document: text)
                    .map { ($0.structure, $0.place.address) }
            }
        }, turnWords: turnWords, board: { registry.coordinator(for: boardID) }, documents: documents,
           documentDesk: .board(boardID, registry: registry), say: say, taskRouter: taskRouter, openCode: openCode,
           changeMap: changeMap, serve: serve, guide: guide, guideHoldsEdits: guideHoldsEdits,
           agentAnswer: agentAnswer,
           loopWalker: loopWalker, walkStopper: walkStopper,
           nextTurnStaged: nextTurnStaged, skillTurnStaged: skillTurnStaged, agentRunStaged: agentRunStaged,
           brainstormStaged: brainstormStaged, stagingBoardID: boardID, decisionStaged: decisionStaged,
           mockupStaged: mockupStaged,
           show: { address in
            await MainActor.run { registry.coordinator(for: boardID)?.showRequested(address) ?? false }
        })
    }

    public func applyTaskRoute(_ route: Decide.BoardTaskRoute, instruction: String, islandIDs: [String],
                               turn: UUID) async {
        await taskRouter?(route, instruction, islandIDs, turn)
    }

    public func showTaskArea(_ taskID: UUID) async {
        guard let board else { return }
        await MainActor.run { _ = board()?.showTaskArea(taskID) }
    }

    /// A voice-only answer is never staged, so the pack's resume path runs here too, once per turn.
    public func replied(_ plan: Decide.TurnPlan, turn: UUID) async {
        await SourceTurnHook.shared.staged(plan, board: stagingBoardID)
        if plan.source != .event { await settlePicture(plan, turn: turn) }
        guard turn != resumeCheckTurn else { return }
        resumeCheckTurn = turn
        await skillTurnStaged?(plan)
    }

    public func applyAgentRun(_ plan: Decide.TurnPlan, turn: UUID?) async {
        guard let step = plan.agentRun else { return }
        if let turn {
            if agentRunApplied.contains(where: { $0.turn == turn && $0.step == step }) {
                Trace.line("agent run step already applied step=\(step.traceName) turn=\(turn)")
                return
            }
            agentRunApplied.append((turn, step))
            if agentRunApplied.count > 32 { agentRunApplied.removeFirst(agentRunApplied.count - 32) }
        }
        await agentRunStaged?(plan, turn)
    }

    public func applyBrainstorm(_ plan: Decide.TurnPlan, turn: UUID?) async {
        guard let step = plan.brainstorm else { return }
        if let turn {
            if brainstormApplied.contains(where: { $0.turn == turn && $0.step == step }) {
                Trace.line("brainstorm step already applied step=\(step.traceName) turn=\(turn)")
                return
            }
            brainstormApplied.append((turn, step))
            if brainstormApplied.count > 32 { brainstormApplied.removeFirst(brainstormApplied.count - 32) }
        }
        await brainstormStaged?(plan, turn)
    }

    public func applyDecision(_ plan: Decide.TurnPlan, turn: UUID?) async {
        guard let step = plan.decision else { return }
        if let turn {
            if decisionApplied.contains(where: { $0.turn == turn && $0.step == step }) {
                Trace.line("decision step already applied step=\(step.traceName) turn=\(turn)")
                return
            }
            decisionApplied.append((turn, step))
            if decisionApplied.count > 32 { decisionApplied.removeFirst(decisionApplied.count - 32) }
        }
        await decisionStaged?(plan, turn)
    }

    public func applyMockup(_ plan: Decide.TurnPlan, turn: UUID?) async {
        guard let mockup = plan.mockupRender else { return }
        if let turn {
            if mockupApplied.contains(turn) {
                Trace.line("render_mockup already applied turn=\(turn) place=\(mockup.traceName)")
                return
            }
            mockupApplied.append(turn)
            if mockupApplied.count > 32 { mockupApplied.removeFirst(mockupApplied.count - 32) }
        }
        await mockupStaged?(plan)
    }

    public func useBlockEditComposer(_ composer: any BlockEditComposing, model: String,
                                     context: @escaping EditableDocumentEditor.Context) async {
        guard let board else { return }
        documents = await MainActor.run {
            EditableDocumentEditor(coordinator: board, composer: composer, context: context, model: model)
        }
    }

    public func useWorkflowCompiler(_ compiler: any WorkflowCompiling) {
        workflowCompiler = compiler
    }

    public func useChangeMapNarrator(_ narrator: any ChangeMapNarrating) {
        changeMapNarrator = narrator
    }

    public func dictate(address: Address, words: String, atCaret: Bool) async {
        guard let board else { return }
        if documents == nil {
            let fallback = await MainActor.run {
                EditableDocumentEditor(coordinator: board, composer: UnavailableBlockEditComposer(),
                                       context: { ([], []) }, model: "voice")
            }
            if documents == nil { documents = fallback }
        }
        if let documents {
            _ = await documents.edit(address, words: words, mode: .dictate, atCaret: atCaret)
        }
    }

    enum PictureClaim: Equatable {
        case noise
        case actsOnWalk
        case takes(String)
        case keeps
    }

    /// A turn takes the picture when its plan writes to the walk's surface. With no walk yet only a
    /// drawing takes it.
    static func pictureClaim(_ plan: Decide.TurnPlan, walkSurface: SurfaceID?,
                             resumesWalk: Bool = false) -> PictureClaim {
        switch plan.intent {
        case .noise: return .noise
        case .control: return .actsOnWalk
        case .offerReply(.accept) where resumesWalk: return .actsOnWalk
        default: break
        }
        for surface in ReadAlong.surfaces(of: plan) {
            switch surface {
            case .whiteboard: return .takes("whiteboard")
            case let .island(id) where id == walkSurface: return .takes("island:" + id)
            case .island: continue
            }
        }
        return .keeps
    }

    /// Takes the picture: the turn owns the walks and the old walk stops. Keeps it: the walk pauses. Noise: a hold is let go.
    private func settlePicture(_ plan: Decide.TurnPlan, turn operation: UUID) async {
        guard let process, let boardID = stagingBoardID else { return }
        let surface = await player?.walkSurface()
        var resumesWalk = false
        if case .offerReply(.accept) = plan.intent, let step = Self.shows(plan).first {
            resumesWalk = await pausedWalk(containing: step, for: plan.actor) != nil
        }
        let claim = Self.pictureClaim(plan, walkSurface: surface, resumesWalk: resumesWalk)
        let op = String(operation.uuidString.prefix(8)).lowercased()
        let hasWalk = surface != nil || process.currentOperation(boardID: boardID) != nil
        switch claim {
        case let .takes(place):
            let previous = process.takePicture(boardID: boardID, operation: operation)
            guard previous != operation else { return }
            Trace.line("walk owner changed turn=\(op) previous="
                       + (previous.map { String($0.uuidString.prefix(8)).lowercased() } ?? "none")
                       + " reason=plan draws on \(place)")
            await player?.stop()
        case .keeps:
            guard hasWalk, process.pause(boardID: boardID, by: operation) else { return }
            let paused = await player?.pause(byTurn: operation) ?? false
            Trace.line("walk kept turn=\(op) playing_paused=\(paused ? "yes" : "no") reason=turn does not take the picture")
        case .noise:
            guard hasWalk, pictureNoiseTurn != operation else { return }
            pictureNoiseTurn = operation
            await player?.releaseHold(reason: "noise turn")
            Trace.line("walk kept turn=\(op) playing_paused=no reason=turn does not take the picture")
        case .actsOnWalk:
            process.clearPause(boardID: boardID)
            await player?.forgetSelfPause()
        }
    }

    static func movesOn(_ plan: Decide.TurnPlan) -> Bool {
        plan.pieces.contains { if case .island = $0.content { $0.target == nil } else { false } }
            || plan.actions.contains { if case .dispatch = $0 { true } else { false } }
    }

    public func stage(_ plan: Decide.TurnPlan) async -> [Decide.Action] {
        await stage(plan, turn: nil)
    }

    public func stage(_ plan: Decide.TurnPlan, turn operation: UUID) async -> [Decide.Action] {
        await stage(plan, turn: Optional(operation))
    }

    private func stage(_ asked: Decide.TurnPlan, turn operation: UUID?) async -> [Decide.Action] {
        // A lookup sent in place of a walk is marked in flight, so follow-ups on its subject send no more agents.
        if let subject = asked.walkLookup, let boardID = stagingBoardID,
           asked.actions.contains(where: { if case .dispatch = $0 { true } else { false } }) {
            PresentationSkillRegistry.shared.noteWalkLookup(board: boardID, subject: subject)
        }
        // While the guide tour's feature segment runs nothing writes into an island or document; the last door, read live.
        var held = asked
        if let write = asked.documentWrite, let guideHoldsEdits, await guideHoldsEdits() {
            Trace.line("guide hold dropped \(write) stop=features version=\(asked.version) at=staging")
            if case .edit = held.intent { held.intent = .answer }
            held.actions.removeAll { if case .amend = $0 { true } else { false } }
        }
        let plan = held
        if let operation, plan.source != .event { await settlePicture(plan, turn: operation) }
        // A turn begins at version 1, or at its first staged version when version 1 was a held
        // pause plan.
        if plan.version <= 1 || (operation != nil && operation != turnID) { turn = [] }
        if let operation { turnID = operation }
        // A turn during a drawing period tells the board whether its words were kept or answered.
        if let speech = plan.drawingSpeech, plan.source != .event,
           drawingTold.map({ $0.turn != operation || $0.speech != speech }) ?? true {
            drawingTold = (operation, speech)
            await MainActor.run {
                switch speech {
                case let .keptAsContext(words): board?()?.publishDrawingSpeech(.speechKeptAsContext(words))
                case .answered: board?()?.publishDrawingSpeech(.answeredWhileDrawing)
                }
            }
        }
        // A revision deciding what already ran returns what ran; one whose earlier run did nothing tries again.
        if plan.version > 1, let earlier = turn.last(where: { Self.sameStaging($0.plan, plan) }),
           !earlier.ran.isEmpty {
            return earlier.ran
        }
        // The step that marks the work sent is applied where it is sent.
        if let step = plan.agentRun, !step.isDispatched { await applyAgentRun(plan, turn: operation) }
        if plan.brainstorm != nil { await applyBrainstorm(plan, turn: operation) }
        if plan.decision != nil { await applyDecision(plan, turn: operation) }
        if plan.mockupRender != nil { await applyMockup(plan, turn: operation) }
        let person = plan.actor
        var ran: [Decide.Action] = []
        // A unit of the held source is written on its island before the plan's view moves.
        await SourceTurnHook.shared.staged(plan, board: stagingBoardID)
        if Self.isProcess(plan) {
            // A walk written again over its own drawing starts from the drawing as it was before the old steps ran.
            if let root = plan.walk?.root, let player, await player.resetIfPlayed(root: root) {
                Trace.line("walk reset before it is written again root=\(root.traceName)")
            }
            process?.record(autoplay: plan.walk?.autoplay ?? false, operation: operation)
        } else if let walk = plan.walk {
            let stored = await walks.walk(root: walk.root, for: person)
            if stored?.steps != walk.steps {
                await walks.push(Self.continuing(walk, from: stored, startOver: Self.startsOver(plan)), for: person)
            }
        }
        var editsDocument = false
        if case let .edit(address, _) = plan.intent, let board {
            if documents == nil {
                let fallback = await MainActor.run {
                    EditableDocumentEditor(coordinator: board, composer: UnavailableBlockEditComposer(),
                                           context: { ([], []) }, model: "voice")
                }
                // A pipeline may install its composer while this actor awaits the main actor.
                if documents == nil { documents = fallback }
            }
            editsDocument = await MainActor.run {
                board()?.editableDocument(address.surface)?.block(address.part ?? "") != nil
            }
        }
        var changeMapRan: [Decide.Action] = []
        for case let .changeMap(action) in plan.actions {
            guard let changeMap else {
                Trace.line("change map action not run action=\(Decide.Action.changeMap(action).traceName) reason=no desk")
                continue
            }
            if await changeMap(action, changeMapNarrator) {
                changeMapRan.append(.changeMap(action))
            } else {
                Trace.line("change map action not run action=\(Decide.Action.changeMap(action).traceName) reason=refused")
            }
        }
        let walksNow = plan.skillSection?.walksLoop == true
        if let operation, operation != loopWalkTurn, operation != parkedCheckTurn {
            parkedCheckTurn = operation
            await nextTurnStaged?(plan.skillSection, walksNow, plan.stopsWalk)
            if operation != resumeCheckTurn {
                resumeCheckTurn = operation
                await skillTurnStaged?(plan)
            }
        }
        // A question the quick plan does not cover waits for the deep run.
        if let question = plan.queuesForDeepRun, let run = plan.queuedForRun, let board = stagingBoardID {
            PresentationSkillRegistry.shared.queueDeepQuestion(question, board: board, for: run)
        }
        if plan.stopsWalk {
            await walkStopper?(plan.answersFeedback ? "feedback" : "plan")
        }
        // A final plan that replaces the pause plan and does not walk drops the walk the pause plan queued.
        if let operation, operation == loopWalkTurn, plan.skillSection?.walksLoop != true {
            loopWalkTurn = nil
            await walkStopper?(LoopNarrator.supersededWalkReason)
        }
        // A walk may wait minutes for its deep run; a later turn that moves on drops it, a question about the island keeps it.
        if let operation, let walking = loopWalkTurn, operation != walking, plan.skillSection?.walksLoop != true,
           Self.movesOn(plan) {
            loopWalkTurn = nil
            await walkStopper?(LoopNarrator.supersededWalkReason)
        }
        if let section = plan.skillSection, section.walksLoop, operation == nil || operation != loopWalkTurn {
            loopWalkTurn = operation
            let started = await loopWalker?(section) ?? false
            Trace.line("skill island walk loop island=\(section.island) started=\(started)")
        }
        // The guide tour answer runs at most once per turn.
        let guideRan = turn.contains { $0.ran.contains { if case .guide = $0 { true } else { false } } }
        for case let .guide(answer) in plan.actions {
            if guideRan {
                Trace.line("guide answer already ran this turn; skipped answer=\(Decide.Action.guide(answer).traceName)")
                continue
            }
            if await guideRunner?(answer) == true { changeMapRan.append(.guide(answer)) }
        }
        // Once per turn, like the guide's: a revised plan must not answer the next item with the same words.
        let answeredAgent = turn.contains { $0.ran.contains { if case .answerAgent = $0 { true } else { false } } }
        for case let .answerAgent(questionID, item, answer) in plan.actions where !answeredAgent {
            if await agentAnswer?(questionID, item, answer) == true {
                changeMapRan.append(.answerAgent(questionID: questionID, item: item, answer: answer))
            }
        }
        switch plan.intent {
        case let .control(control, root):
            ran = await self.control(control, root: root, for: person)
        case .offerReply(.accept):
            if let step = Self.shows(plan).first,
               let walk = await pausedWalk(containing: step, for: person) {
                ran = await self.control(.resume, root: walk.root, for: person)
            } else {
                ran = await showAll(Self.shows(plan))
            }
        case let .edit(address, mode) where editsDocument:
            // Speak first (latency tenet): the edit lands later; staging returns the amend at once.
            if let documents, let board {
                let words = plan.editWords ?? ""
                let say = self.say
                Task { @MainActor in
                    board()?.setWritingFocus(address.surface)
                    _ = board()?.showRequested(Address(surface: address.surface))
                    let atCaret = board()?.editableCaret == address
                    board()?.hosts.existingHost(for: address.surface)?.send(.setStatus("Updating…"))
                    let changed = await documents.edit(address, words: words, mode: mode, atCaret: atCaret,
                                                       shape: plan.blockShape)
                    if changed, board()?.editableDocument(address.surface)?.sent != nil {
                        board()?.refreshDocumentHeader(address.surface)
                    } else {
                        board()?.hosts.existingHost(for: address.surface)?.send(.setStatus(
                            changed ? "Saved" : "Couldn’t update this section. Please try again or type the change."))
                    }
                    if !changed { await say?(SpokenFailure.editFailed) }
                }
            }
            ran = [.amend(address)]
        case let .showBrief(words):
            let outcome = await MainActor.run { board?()?.onBriefRequested?(words) }
            ran = (outcome?.shown.map { [.show(Address(surface: $0))] } ?? [])
                + (outcome?.line.map { [.say($0)] } ?? [])
        case let .workflow(workflowTurn):
            ran = await workflow(workflowTurn, version: plan.version)
        case let .sendDocument(surface):
            await MainActor.run { board?()?.requestDocumentAction(surface, action: "send") }
            ran = []
        case let .splitBrief(source):
            ran = await splitBrief(source, words: plan.editWords ?? "")
        case let .createDocument(kind):
            ran = await createDocument(kind)
        case let .focusDocument(surface):
            ran = await focusDocument(surface)
        case .edit(_, .dictate):
            ran = []
        case let .undo(address):
            let undone = await MainActor.run {
                board?()?.undoChange(in: address.surface, blockID: address.part) != nil
            }
            ran = undone ? [.amend(address)] : []
        case .endFocus:
            await MainActor.run { board?()?.setWritingFocus(nil) }
            ran = []
        case let .show(address) where address.filePath != nil:
            let path = address.filePath ?? ""
            let opened = await openCode?(path) ?? false
            Trace.line("code look staged path=\(path) opened=\(opened)")
            ran = opened ? [.show(address)] : []
        case let .present(address):
            let presented = await MainActor.run { board?()?.presentIsland(address.surface) ?? false }
            ran = presented ? [.present(address)] : []
        case .restorePresentation:
            let restored = await MainActor.run { () -> Bool in
                guard let canvas = board?()?.canvas, canvas.presentedIslandID != nil else { return false }
                canvas.endPresentation("restore canvas view")
                return true
            }
            ran = restored ? [.restorePresentation] : []
        case let .serve(control, address):
            // A start that only asked for consent, or ran nothing, replaces the plan's "Started …" line.
            let outcome = await serveRunner?(control, address.surface) ?? .failed
            Trace.line("serve control staged control=\(control.rawValue) island=\(address.surface) outcome=\(outcome)")
            switch outcome {
            case .done:
                ran = [.serve(control, address)]
            case .awaitingConsent, .failed:
                let title = await MainActor.run { board?()?.previewDescriptor(for: address.surface)?.title } ?? ""
                ran = [.say(outcome == .awaitingConsent ? Decide.Line.serveNeedsConsent(control, title: title)
                            : Decide.Line.serveFailed(control, title: title))]
            }
        default:
            if Self.isDrawingReply(plan) {
                // A drawing reply lights the changed element; the view moves only when it is off
                // screen.
                for address in Self.shows(plan) {
                    let shown = await MainActor.run { board?()?.showInPlace(address) ?? false }
                    if shown { ran.append(.show(address)) }
                }
            } else {
                ran = await showAll(await blockFallback(Self.shows(plan)))
            }
        }
        ran += changeMapRan
        turn.append((plan, ran))
        return ran
    }

    /// The notepad keeper leaves a turn that wrote a document to what the person asked for.
    var turnWroteDocument: Bool {
        turn.contains { staged in
            switch staged.plan.intent {
            case .createDocument, .focusDocument, .edit, .sendDocument, .splitBrief, .undo: true
            default: false
            }
        }
    }

    // MARK: - Workflows

    /// A compile runs one model call in the background and the board shows the sheet; a later version of the turn does nothing.
    private func workflow(_ workflowTurn: Decide.WorkflowTurn, version: Int) async -> [Decide.Action] {
        guard let board else { return [] }
        if version > 1, turn.contains(where: { if case .workflow = $0.plan.intent { true } else { false } }) {
            return []
        }
        guard case let .compile(words, typed) = workflowTurn else {
            let line = await MainActor.run { () -> String? in
                // A cancel while a compile runs drops it: no sheet appears.
                if workflowTurn == .cancel, let coordinator = board(), coordinator.workflowCompileID != nil {
                    coordinator.workflowCompileID = nil
                    Trace.line("workflow compile dropped: cancelled")
                    return Decide.Line.workflowCancelled
                }
                return board()?.onWorkflowTurn?(workflowTurn)
            }
            return line.map { [.say($0)] } ?? []
        }
        guard let compiler = workflowCompiler else {
            Trace.line("workflow compile skipped: no compiler on this board")
            return [.say(Decide.Line.workflowUnavailable)]
        }
        let compileID = UUID()
        let drawing = await MainActor.run { () -> String? in
            board()?.workflowCompileID = compileID
            return board()?.workflowDrawing()
        }
        Trace.line("workflow compile started drawing=\(drawing != nil) typed=\(typed)")
        let say = self.say
        Task {
            let draft = await compiler.compile(words: words, drawing: drawing)
            let line = await MainActor.run { () -> String? in
                guard let coordinator = board(), coordinator.workflowCompileID == compileID else {
                    Trace.line("workflow compile result dropped: cancelled or replaced")
                    return nil
                }
                coordinator.workflowCompileID = nil
                guard let line = coordinator.onWorkflowCompiled?(draft, typed) else { return nil }
                // The board's door writes the line for a typed request and says it for a spoken one; `say` only speaks.
                if let deliver = coordinator.onWorkflowLine {
                    deliver(line, typed)
                    return nil
                }
                return line
            }
            if let line { await say?(line) }
        }
        return []
    }

    // MARK: - Briefs

    /// "Move this into a separate brief" mints a focused brief and removes that content from the
    /// source.
    private func splitBrief(_ source: Address, words: String) async -> [Decide.Action] {
        guard let board, let documents else { return [] }
        let made: (source: Address, copy: Address)? = await MainActor.run {
            guard let canvas = board(), let doc = canvas.editableDocument(source.surface),
                  let part = source.part.flatMap({ doc.block($0) == nil ? nil : $0 }) ?? Self.block(about: words, in: doc),
                  let block = doc.block(part) else { return nil }
            let title = block.markdown.split(whereSeparator: \.isWhitespace).prefix(7).joined(separator: " ")
            let id = canvas.mintEditable(kind: .brief, title: title,
                                         blocks: EditableBlock.split("## Task\n\n" + block.markdown,
                                                                     keeping: EditableBlock.newID()),
                                         cause: "split brief")
            guard let task = canvas.editableDocument(id)?.blocks.first(where: { $0.kind != .heading }) else { return nil }
            _ = canvas.showRequested(Address(surface: id))
            return (Address(surface: source.surface, part: part), Address(surface: id, part: task.id))
        }
        guard let made else { return [] }
        Trace.line("brief split source=\(made.source.traceName) new=\(made.copy.surface)")
        let say = self.say
        Task { @MainActor in
            async let kept = documents.edit(made.copy, words: "Keep only what the person asked to move into this "
                                            + "new brief, and drop the rest. The person said: " + words,
                                            mode: .instruct, atCaret: false)
            async let removed = documents.edit(made.source, words: "Remove what the person asked to move into a "
                                               + "separate brief, and keep the rest. The person said: " + words,
                                               mode: .instruct, atCaret: false)
            let (keptLanded, removedLanded) = await (kept, removed)
            if !keptLanded || !removedLanded { await say?(SpokenFailure.editFailed) }
        }
        return [.show(Address(surface: made.copy.surface))]
    }

    @MainActor
    static func block(about words: String, in doc: EditableDocument) -> String? {
        let terms = BoardRetrievalPrefetch.contentWords(words)
        let body = doc.blocks.filter { $0.kind != .heading }
        let best = body.map { ($0.id, terms.intersection(BoardRetrievalPrefetch.contentWords($0.markdown)).count) }
            .max { $0.1 < $1.1 }
        if let best, best.1 > 0 { return best.0 }
        return doc.lastEditedBlockID ?? body.first?.id
    }

    // MARK: - Walks

    private func control(_ control: Decide.WalkControl, root: Address?,
                         for person: Patch.Actor) async -> [Decide.Action] {
        guard let walk = await walks.walk(root: root, for: person) else { return [] }
        let root = walk.root
        switch control {
        case .pause, .stop:
            await player?.stop()
            if let now = await walks.walk(root: root, for: person), !now.isPaused {
                await walks.pause(atLastFullyPlayed: now.cursor == nil ? nil : 0,
                                  chunkSteps: [now.cursor ?? 0], root: root, for: person)
            }
            return []
        case .next, .back, .goto, .resume:
            break
        }
        // A walk claims the step only once its apply ran.
        if let player, await player.hasPlayback(root: root) {
            let from: Int
            switch control {
            case .next: from = (walk.cursor ?? -1) + 1
            case .back: from = max(0, (walk.cursor ?? 0) - 1)
            case let .goto(index): from = index
            default: from = (walk.pausedAt ?? walk.cursor ?? -1) + 1
            }
            guard walk.steps.indices.contains(from) else { return [] }
            let wasAutoplaying = await player.isAutoplaying(root: root)
            let continuous = control == .resume || control == .goto(0)
                || (!walk.isPaused && (walk.autoplay || wasAutoplaying))
            await player.stop()
            // Only an explicit start over says the start line again.
            if control == .goto(0) { await player.forgetIntro(root: root) }
            let applied = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                Task {
                    await player.play(root: root, from: from, continuous: continuous,
                                      resetFirst: from == 0 ? true : nil,
                                      onFirstApplied: { done.resume(returning: $0) })
                }
            }
            return applied ? [.show(walk.steps[from])] : []
        }
        let step: Address?
        switch control {
        case .next:
            step = Self.shown(await walks.next(root: root, for: person))
        case .back: step = await walks.back(root: root, for: person)
        case let .goto(index): step = await walks.goto(index, root: root, for: person)
        default:
            await walks.resume(autoplay: false, root: root, for: person)
            step = Self.shown(await walks.next(root: root, for: person))
        }
        guard let step, await show(step) else { return [] }
        return [.show(step)]
    }

    private static func shown(_ result: WalkStacks.NextResult) -> Address? {
        switch result {
        case let .moved(address): address
        case let .finished(_, nowShowing): nowShowing
        case .noWalk: nil
        }
    }

    private func pausedWalk(containing step: Address, for person: Patch.Actor) async -> Walk? {
        await walks.snapshot().walks(for: person).last { $0.isPaused && $0.steps.contains(step) }
    }

    // MARK: - Shows

    static func isDrawingReply(_ plan: Decide.TurnPlan) -> Bool {
        plan.source == .event && plan.showsInPlace
    }

    private func showAll(_ addresses: [Address]) async -> [Decide.Action] {
        var ran: [Decide.Action] = []
        for address in addresses {
            if await show(address) { ran.append(.show(address)) }
        }
        // Moving the view to another island ends notepad writing, so the next words are not dictated into it.
        let shownSurfaces = ran.compactMap { action -> SurfaceID? in
            if case let .show(address) = action { return address.surface }
            return nil
        }
        if !shownSurfaces.isEmpty, let board {
            await MainActor.run {
                guard let canvas = board(), let focus = canvas.writingFocus, focus == canvas.notepadID,
                      shownSurfaces.contains(where: { $0 != focus }) else { return }
                canvas.setWritingFocus(nil)
            }
        }
        return ran
    }

    /// A root show becomes a show of the island's single block matching the words' diagram/table/list. Fallback only.
    private func blockFallback(_ addresses: [Address]) async -> [Address] {
        guard let structures, addresses.contains(where: { $0.part == nil }) else { return addresses }
        guard let words = await turnWords?(), let wanted = AppBoardStateProvider.structureNamed(in: words)
        else { return addresses }
        var out: [Address] = []
        for address in addresses {
            guard address.part == nil, !addresses.contains(where: { $0.surface == address.surface && $0.part != nil })
            else { out.append(address); continue }
            let matching = await structures(address.surface).filter { $0.structure == wanted }
            if matching.count == 1 {
                Trace.line("plan staging: show of island \(address.surface) narrowed to its "
                                     + "\(wanted.rawValue) block \(matching[0].address.part ?? "")")
                out.append(matching[0].address)
            } else if matching.isEmpty,
                      let onBoard = await boardStructures?().filter({ $0.structure == wanted }), onBoard.count == 1 {
                Trace.line("plan staging: island \(address.surface) holds no \(wanted.rawValue); "
                                     + "showing the only one on the board, \(onBoard[0].address.traceName)")
                out.append(onBoard[0].address)
            } else {
                out.append(address)
            }
        }
        return out
    }

    private static func shows(_ plan: Decide.TurnPlan) -> [Address] {
        var addresses: [Address] = []
        if case let .show(address) = plan.intent { addresses.append(address) }
        for case let .show(address) in plan.actions where !addresses.contains(address) {
            addresses.append(address)
        }
        return addresses
    }

    /// A walk re-made with the same root but changed steps keeps the step in view, so "next" goes on from it.
    static func continuing(_ walk: Walk, from stored: Walk?, startOver: Bool) -> Walk {
        guard !startOver, walk.cursor == nil, let stored, let current = stored.current,
              let index = walk.steps.firstIndex(of: current) else { return walk }
        return Walk(root: walk.root, steps: walk.steps, label: walk.label, cursor: index, autoplay: walk.autoplay,
                    way: walk.way)
    }

    static func startsOver(_ plan: Decide.TurnPlan) -> Bool {
        if case .control(.goto(0), _) = plan.intent { return true }
        return false
    }

    static func isProcess(_ plan: Decide.TurnPlan) -> Bool {
        plan.pieces.contains { if case .steps = $0.content { true } else { false } }
    }

    private static func sameStaging(_ a: Decide.TurnPlan, _ b: Decide.TurnPlan) -> Bool {
        a.intent == b.intent && a.walk == b.walk && a.actions == b.actions && a.actor == b.actor
    }
}

/// What the whiteboard presenter asks of a turn, and the one owner of which turn owns the picture.
/// Late results of a former owner drop.
public final class WhiteboardProcessIntent: @unchecked Sendable {

    private let lock = Lock()
    private var current: [UUID: UUID] = [:]
    /// A script that lands while this is set does not play on its own.
    private var pausedBy: [UUID: UUID] = [:]
    private var started: [UUID: UUID] = [:]
    /// Kept by turn, so a late writer cannot take the plan the next turn staged. Newest last; at most `pendingLimit`.
    private var pending: [(operation: UUID?, autoplay: Bool)] = []
    private static let pendingLimit = 4
    private var decided: [UUID?: Bool] = [:]

    public init() {}

    /// Drops what was staged under no turn; the picture's owner changes only in `takePicture`.
    public func turnStarted(boardID: UUID? = nil, operation: UUID? = nil) {
        lock.withLock {
            guard let boardID, let operation else {
                pending = []
                decided = [:]
                return
            }
            guard started[boardID] != operation else { return }
            started[boardID] = operation
            // An earlier turn's plan stays: its writer may still read it.
            pending.removeAll { $0.operation == nil }
        }
    }

    /// The old owner's decisions and late results drop. Returns the old owner.
    @discardableResult
    public func takePicture(boardID: UUID, operation: UUID) -> UUID? {
        lock.withLock {
            pausedBy[boardID] = nil
            let previous = current[boardID]
            guard previous != operation else { return previous }
            if let previous {
                decided[previous] = nil
                pending.removeAll { $0.operation == previous }
            }
            decided[UUID?.none] = nil
            current[boardID] = operation
            return previous
        }
    }

    /// Returns false when the same turn paused it already.
    @discardableResult
    public func pause(boardID: UUID, by operation: UUID) -> Bool {
        lock.withLock {
            guard pausedBy[boardID] != operation else { return false }
            pausedBy[boardID] = operation
            return true
        }
    }

    public func clearPause(boardID: UUID) {
        lock.withLock { pausedBy[boardID] = nil }
    }

    public func forget(boardID: UUID) {
        lock.withLock {
            current[boardID] = nil
            pausedBy[boardID] = nil
            started[boardID] = nil
        }
    }

    public func pausingTurn(boardID: UUID) -> UUID? {
        lock.withLock { pausedBy[boardID] }
    }

    /// A result with no operation, or on a board no turn took yet, owns it.
    public func owns(_ operation: UUID?, boardID: UUID) -> Bool {
        guard let operation else { return true }
        return lock.withLock { current[boardID].map { $0 == operation } ?? true }
    }

    public func currentOperation(boardID: UUID) -> UUID? {
        lock.withLock { current[boardID] }
    }

    public func record(autoplay: Bool, operation: UUID? = nil) {
        lock.withLock {
            pending.removeAll { $0.operation == operation }
            pending.append((operation: operation, autoplay: autoplay))
            if pending.count > Self.pendingLimit { pending.removeFirst(pending.count - Self.pendingLimit) }
        }
    }

    /// With an operation, takes only its own plan or one filed under no turn; without, the newest.
    private func takePending(_ operation: UUID?) -> Bool? {
        let index = pending.lastIndex { $0.operation == operation }
            ?? (operation == nil ? pending.indices.last : pending.lastIndex { $0.operation == nil })
        guard let index else { return nil }
        return pending.remove(at: index).autoplay
    }

    /// A process plan staged this turn makes a new drawing; otherwise a pure replay request replays the last walked drawing.
    public func process(question: String, operation: UUID? = nil)
        -> (stepwise: Bool, requestedSteps: Int?, startOver: Bool) {
        let steps = Self.requestedSteps(in: question)
        return lock.withLock {
            if let autoplay = takePending(operation) {
                decided[operation] = autoplay
                return (true, steps, false)
            }
            guard Self.isReplayRequest(question) else { return (false, nil, false) }
            decided[operation] = true
            return (true, steps, true)
        }
    }

    /// Never once the operation lost the picture, nor while another turn has the walk paused.
    public func takeScriptAutoplay(boardID: UUID? = nil, operation: UUID? = nil) -> Bool {
        lock.withLock {
            let autoplay = decided.removeValue(forKey: operation) ?? false
            if let boardID, let pauser = pausedBy[boardID], pauser != operation { return false }
            guard let boardID, let operation, let now = current[boardID] else { return autoplay }
            return autoplay && now == operation
        }
    }

    static let replayFiller: Set<String> = [
        "can", "could", "would", "will", "you", "please", "ok", "okay", "now", "just", "so", "and", "then", "canvas",
        "hey", "let's", "lets", "us",
    ]

    static let replayRequests: Set<String> = [
        "animate it", "animate that", "animate this", "animate it again",
        "play it", "play that", "play it again", "play that again", "replay", "replay it", "replay that",
        "start over", "start it over", "start again", "start from the beginning", "from the start",
        "from the beginning", "run it again", "run that again", "do it again", "again", "one more time",
        "show it again", "walk me through it again", "go through it again", "restart", "restart it",
    ]

    /// Matched on whole words: "draw it again with a retry box" is a drawing request, not a replay.
    static func isReplayRequest(_ question: String) -> Bool {
        var words = question.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        while let first = words.first, replayFiller.contains(first) { words.removeFirst() }
        while let last = words.last, replayFiller.contains(last) { words.removeLast() }
        return replayRequests.contains(words.joined(separator: " "))
    }

    /// Only a plural counts, so "one step at a time" is no count.
    public static func requestedSteps(in question: String) -> Int? {
        let words = ["two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
                     "nine": 9, "ten": 10, "eleven": 11, "twelve": 12]
        let tokens = question.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for (index, token) in tokens.enumerated() where index + 1 < tokens.count && tokens[index + 1] == "steps" {
            if let number = Int(token) ?? words[token], number > 1 { return min(number, Walk.maxSteps) }
        }
        return nil
    }
}

private struct UnavailableBlockEditComposer: BlockEditComposing {
    func compose(_ input: BlockEditInput) async -> String? { nil }
}
