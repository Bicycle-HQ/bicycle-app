import Base
import Runtime
import KnowledgeBase
import Perceive
import Decide
import Compose
import Stage
import Work
import CanvasAssembly
import EmbeddingKit
import JournalKit
import AppKit
import Foundation
import Observation
import Synchronization

/// The app's wiring: builds the modules, connects their ports, holds view state. Behaviour lives in the modules.
@MainActor
@Observable
final class AppModel {

    let manager: SessionManager

    /// `nil` when it would not open: Canvas then uses the JSON card store.
    let journal: Journal?

    let voice = VoiceModel()

    let demoRecorder = DemoRecorder()

    let canvasRegistry = CanvasCoordinatorRegistry()
    @ObservationIgnored lazy var guideTourV2 = GuideTourV2(app: self)
    /// Boards kept out of the sidebar for now (a guide tour's replay board during its feature segments).
    var railHeldBoards: Set<UUID> = []
    /// A second Walk click on a card still starting is ignored.
    @ObservationIgnored var walkStarting: Set<String> = []
    /// Boards whose sketch holds an unplayed map walk, with the sketch island's id; shows "Walk me through this".
    var sketchWalkWaiting: [UUID: String] = [:]
    /// Built at launch only with the hidden `syncBoardsToCloud` setting on.
    @ObservationIgnored var boardCloudSync: HostBoardSync?
    @ObservationIgnored var boardCloudSyncHost: MacBoardSyncHost?
    /// True from launch until onboarding or the tour prompt takes over; the launch knowledge-base run waits.
    @ObservationIgnored private var knowledgeBaseLaunchHold = false
    /// Counts holds, so a stale safety release does not lift a newer hold.
    @ObservationIgnored private var knowledgeBaseHoldEpoch = 0
    @ObservationIgnored private var knowledgeBaseHeld = false
    @ObservationIgnored lazy var browserLane = AppBrowserLane(canvasRegistry: canvasRegistry, consents: consents)
    @ObservationIgnored var briefOrigins: [SurfaceID: (AgentSession, ConfirmedBrief, LookupVerb)] = [:]
    /// A turn's dispatches, gathered for its one hand-off line.
    @ObservationIgnored var pendingHandOffs: [UUID: (briefs: [String], runs: [UUID])] = [:]
    @ObservationIgnored var briefChosenVerbs: Set<SurfaceID> = []
    /// What Send gives the agent when the brief's doc shows a readable summary instead.
    @ObservationIgnored var sendingBriefs: Set<SurfaceID> = []
    /// Boards whose unanswered question was asked again this launch.
    @ObservationIgnored var remindedWaits: Set<UUID> = []
    /// Bumped when any board's asks change, so views reading `openAsks` redraw.
    var asksRevision = 0

    @ObservationIgnored lazy var boardContextProvider = BoardContextProvider(registry: canvasRegistry)

    @ObservationIgnored let walkRegistry = WalkRegistry()
    @ObservationIgnored lazy var boardEvents = BoardEventRouter(
        walkRegistry: walkRegistry, narrator: loopNarrator, voice: voice, registry: canvasRegistry, events: self,
        drawingWait: { TimeInterval(AppSettings.drawingWaitSeconds) })
    @ObservationIgnored lazy var stagingFactory = StagingAssembly.factory(
        registry: canvasRegistry, walkRegistry: walkRegistry, whiteboardProcess: whiteboardProcess,
        boardContextProvider: boardContextProvider, reportStore: reportStore, manager: manager, speaker: voice)
    @ObservationIgnored let whiteboardProcess = WhiteboardProcessIntent()
    @ObservationIgnored let whiteboardScripts = WalkScriptStore()

    let serveSupervisor = ServeSupervisor()
    /// Remote access: the loopback server `tailscale serve` exposes. Off until `startRemoteHost()`.
    @ObservationIgnored private var remoteHost: Task<RemoteHostStarted, Error>?
    struct RemoteHostStarted: Sendable { let host: RemoteHost; let port: Int }

    /// Idempotent: a running or starting host is the one answered. Remote boards run on the shared engine.
    func startRemoteHost() async throws -> (port: Int, environmentID: String, runID: String) {
        let starting = remoteHost ?? {
            let lane = voice.sharedCoreLane()
            let host = RemoteHost(
                auth: RemoteAuth(signedInUserID: { await BicycleAccount.shared.session?.userID }),
                events: { event in await lane.send(event) },
                commands: { await lane.commands })
            let task = Task { RemoteHostStarted(host: host, port: try await host.start()) }
            remoteHost = task
            return task
        }()
        do {
            let started = try await starting.value
            return (started.port, RemoteHost.environmentID, RemoteHost.runID)
        } catch {
            if remoteHost == starting { remoteHost = nil }
            throw error
        }
    }

    func stopRemoteHost() {
        guard let starting = remoteHost else { return }
        remoteHost = nil
        Task { try? await starting.value.host.stop() }
    }

    @ObservationIgnored private(set) lazy var px0Servers = Px0Server(supervisor: serveSupervisor)
    @ObservationIgnored private(set) lazy var servedAutoStart = ServedPreviewAutoStart(model: self)
    @ObservationIgnored var slideCommentWatchers: [ServeKey: SlideCommentWatcher] = [:]
    @ObservationIgnored private(set) lazy var slideCommentOffers = makeSlideCommentOffers()
    /// Open-slide comments waiting to be applied, by deck folder; a new offer replaces it.
    var slideApplies: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private(set) lazy var slidesSetup = SlidesSetup(
        handoffs: previewHandoffs, supervisor: serveSupervisor, registry: canvasRegistry,
        boardIDs: { [weak self] in self?.manager.boards.map(\.id) ?? [] })

    private(set) var workingMemoryCacheWriter: WorkingMemoryCacheWriter?

    private(set) var boardRetrieval: BoardRetrievalService?

    /// Held here so a download outlives the Settings window.
    let localModels = LocalModelManager(specs: [GraniteEmbedder.spec, ColbertReranker.spec])

    let pasteBanner = PasteBanner()
    let pasteTray = PasteTray()
    let drafts = BoardDrafts()

    let workingIslands: WorkingIslandDriver

    let boardActivity: ActivityRecorder?

    let authoring: AuthoringCoordinator

    let followUps: FollowUpDriver

    let previewHandoffs: PreviewHandoffDriver

    let signals: SignalLedger?

    let speechModels = SpeechModelManager()

    let hotkey = GlobalHotkey()
    let wisprMode = WisprMode()

    let cameraRouter = CameraRouter()

    private let hud = RecordingHUDController()

    private let briefPanel = BriefPanelController()

    private(set) var isTranscribingDictation = false

    var isShowingDispatchOptions: Bool {
        get { dispatchService.isShowingOptions }
        set { dispatchService.isShowingOptions = newValue }
    }

    var pendingLookupDispatch: (
        session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb
    )? {
        get { dispatchService.pending }
        set { dispatchService.pending = newValue }
    }

    let dispatchService: DispatchService
    let iterationLoop: IterationLoop
    let workflowRunner: WorkflowRunner
    /// Nothing runs before Run.
    var pendingWorkflow: PendingWorkflow?
    var savedWorkflowNames: [String] = []
    @ObservationIgnored var pendingWorkflowMarks: WorkflowBoardMarks?
    @ObservationIgnored var runningWorkflowMarks: WorkflowBoardMarks?
    @ObservationIgnored var workflowObservationArmed = false

    let dispatchLauncher: DispatchLauncher
    let backgroundTasks: BackgroundTaskControl
    let browserTabOpener: BrowserTabOpener
    let islandActions: IslandActionRouter
    let loopNarrator: LoopNarrator
    let evidenceOpener: EvidenceOpener
    let reportDelivery: ReportDelivery
    @ObservationIgnored lazy var voiceTurns = VoiceTurnPresenter(
        manager: manager, followUps: followUps, authoring: authoring, outcomes: outcomeHandler,
        boardContext: boardContextProvider, registry: canvasRegistry, whiteboard: whiteboardPresenter)
    @ObservationIgnored lazy var whiteboardPresenter = CollaborationPresenter.make(
        registry: canvasRegistry, manager: manager, journal: journal, boardContextProvider: boardContextProvider,
        voice: voice, whiteboardProcess: whiteboardProcess,
        adopter: WalkScriptAdopter(registry: canvasRegistry, whiteboardProcess: whiteboardProcess,
                                   staging: stagingFactory),
        scripts: whiteboardScripts)

    var pendingDispatchVerb: LookupVerb { dispatchService.pendingVerb }
    var pendingDispatchBrief: String { pendingLookupDispatch?.pending.brief ?? "" }
    var pendingDispatchOperationID: UUID? { pendingLookupDispatch?.pending.operationID }
    var pendingDispatchIterations: Int { pendingLookupDispatch?.pending.iterations ?? 1 }

    /// Iterations are asked first.
    var stepFailure: StepFailurePrompt? {
        iterationLoop.failure?.prompt ?? workflowRunner.failure?.prompt
    }

    /// File > Resume Session…: the New Board sheet, on "Resume a chat".
    var isShowingMenuResume = false

    /// The board whose share sheet is open.
    var shareSheetBoard: Board?

    var isShowingStepFailure: Bool {
        get { stepFailure != nil }
        set { if !newValue { stopFailedStep() } }
    }

    func retryFailedStep() {
        switch stepFailure?.source {
        case .iteration: iterationLoop.retry()
        case .workflow: workflowRunner.retry()
        case nil: break
        }
    }

    func skipFailedStep() {
        switch stepFailure?.source {
        case .iteration: iterationLoop.skip()
        case .workflow: workflowRunner.skip()
        case nil: break
        }
    }

    func stopFailedStep() {
        switch stepFailure?.source {
        case .iteration: iterationLoop.stop()
        case .workflow: workflowRunner.stop()
        case nil: break
        }
    }

    var isShowingWorkflowQuestion: Bool {
        get { workflowRunner.question != nil }
        set { if !newValue, workflowRunner.question != nil { workflowRunner.stopWorkflow() } }
    }

    var pendingDispatchSelection: DispatchChoice? {
        get { dispatchService.selection }
        set { dispatchService.selection = newValue }
    }

    var pendingDispatchDefaults: DispatchChoice {
        AppSettings.current.dispatchDefaults(for: pendingDispatchVerb)
    }

    /// In automatic mode the sheet does not offer a model and effort that Jev will replace.
    var pendingDispatchRoutingMode: BackgroundModelRoutingMode {
        AppSettings.current.backgroundModelRoutingMode
    }

    @ObservationIgnored var eventSink: any EventSink = NoEventSink()
    @ObservationIgnored var workBaselines: [UUID: WorkTreeSnapshot.Baseline] = [:]
    @ObservationIgnored lazy var pasteOpener = PastedPullRequestOpener(
        live: { [weak self] in self?.voice.conversationIsLive ?? false },
        talking: { [weak self] in self?.voice.isTurnInProgress ?? false },
        boardOnScreen: { [weak self] in self?.manager.selectedBoard?.id },
        wait: { DevModeStore.shared.effective.pasteOpeningWaitSeconds },
        skillIsland: { PresentationSkillRegistry.shared.skillIsland(board: $0) },
        offer: { [weak self] pr, _ in self?.eventSink.receive(.pastedPullRequest(pr)) })
    let consents = ConsentCoordinator()
    let reportStore = ReportStore()
    let outcomeHandler: IslandOutcomeHandler
    let consentWiring: ConsentWiring
    let pasteIntake = PasteIntake()
    let globalKey = GlobalKeyInput<AppModel>()
    @ObservationIgnored lazy var completionToggle = CompletionDetectionToggle(target: manager)

    let systemNotifier = SystemNotifier()

    @ObservationIgnored private(set) lazy var boardStatus = BoardStatusModel(model: self)

    typealias LogEntry = SessionManager.LogEntry

    private let launchGuard: LaunchGuard?

    init() {
        // FIRST, before anything can touch CoreML: a half-written MPSGraph package from a killed run is renamed before it is read.
        if let caches = LaunchGuard.defaultCachesDirectory() {
            var sentry = LaunchGuard(cachesDirectory: caches)
            sentry.trace = { AppModel.trace($0) }
            sentry.beginLaunch()
            launchGuard = sentry
        } else {
            launchGuard = nil
        }

        let journalPath = SupportDirectories.supportDirectory.appendingPathComponent("journal.sqlite").path
        var openError: String?
        let journal: Journal?
        do {
            journal = try Journal(path: journalPath)
        } catch {
            journal = nil
            openError = error.localizedDescription
        }
        self.journal = journal
        if let journal {
            TurnRecords.attach(journal)
            AgentRunStore.shared.attach(journal)
            BrainstormStore.shared.attach(journal)
            DecisionStore.shared.attach(journal)
        }
        self.signals = journal.map { SignalLedger(store: $0) }
        // Set before the managers below index anything.
        AppRoutes.installCodeSymbolsParser()

        if let journal {
            let migrated = JournalBackfill.runIfNeeded(journal: journal, legacy: CanvasStore())
            Trace.line("journal opened at \(journalPath); backfilled \(migrated) card(s)")
            let retrieval = BoardRetrievalService.local(store: journal,
                                                        lexicalCache: BoardLexicalMemoryIndex(journal: journal),
                                                        isEnabled: { AppSettings.retrievalEnabled },
                                                        waitsForEmbedder: true)
            self.boardRetrieval = retrieval
            voice.boardRetrieval = retrieval
            let memoryStore = JournalWorkingMemoryStore(journal: journal)
            manager = SessionManager(outcomeStore: JournalOutcomeStore(journal: journal),
                                     dispatchLedger: journal,
                                     lookups: LookupCoordinator(ledger: journal),
                                     workingMemory: AppRoutes.workingMemoryWiring(ledger: journal, registry: canvasRegistry,
                                                                             boardRetrieval: retrieval.index,
                                                                             boardDocuments: journal),
                                     memoryStore: memoryStore)
            let boardFolders = manager.boardFolders
            voice.memoryStore = RepoSummaryMemoryStore(base: memoryStore) { boardFolders.folder($0) }
            voice.onTalkChanged = { [weak manager] repoPath, open in
                Task { await manager?.talkChanged(repoPath: repoPath, open: open) }
            }
            let kbScheduler = manager.kbScheduler
            voice.indexingInProgress = { kbScheduler?.overlayPending(boardID: $0) ?? false }
            let cacheWriter = WorkingMemoryCacheWriter(store: memoryStore)
            self.workingMemoryCacheWriter = cacheWriter
            manager.lookups.workingMemory = cacheWriter
            manager.lookups.boardRetrieval = retrieval.index
            manager.lookups.changesProjectCut = { DevModeStore.shared.effective.changesProject }
            manager.outcomes.dispatchLedger = journal
            manager.outcomes.conversationLedger = journal
            voice.conversationLedger = journal
            manager.conversationLedger = journal
            journal.observeUserTurns { [weak manager] boardID in
                Task { @MainActor in manager?.userTurnWritten(boardID: boardID) }
            }
            manager.purgeLedger = journal
            manager.clearLedger = journal
            manager.duplicateLedger = journal
            manager.boardTasks.ledger = journal
        } else {
            manager = SessionManager(workingMemory: AppRoutes.workingMemoryWiring(ledger: nil, registry: canvasRegistry))
        }
        // Provisional label at once, then a background Haiku label; never awaited by a turn.
        manager.boardTasks.labeler = { instruction, _ in
            await BoardNamer.taskLabelDirect(instruction: instruction)
        }
        if let openError {
            manager.noteStartupIssue("Journal unavailable — using the JSON card store", openError)
        }
        dispatchService = DispatchService(manager: manager, wording: DispatchWordingAssembly())
        consentWiring = ConsentWiring(manager: manager, consents: consents, voice: voice)
        dispatchLauncher = DispatchLauncher(manager: manager, service: dispatchService)
        iterationLoop = IterationLoop(manager: manager)
        workflowRunner = WorkflowRunner(manager: manager, launcher: dispatchLauncher)
        backgroundTasks = BackgroundTaskControl(manager: manager, service: dispatchService,
                                                launcher: dispatchLauncher)
        browserTabOpener = BrowserTabOpener(manager: manager, canvases: RegistryBrowserTabCanvases(registry: canvasRegistry))

        let activityRecorder = journal.map { ActivityRecorder(ledger: $0) }
        self.boardActivity = activityRecorder
        let workingIslandDriver = AuthoringAssembly.workingIslands(
            registry: canvasRegistry, activity: activityRecorder, manager: manager, routes: AppAuthoringRoutes())
        workingIslands = workingIslandDriver

        let openUIPrompt = OpenUIPrompt.load()
        if openUIPrompt == nil {
            Trace.line(
                "authoring: OpenUI system prompt MISSING from the bundle — documents will be unreliable;"
                    + " run `make openui-bundle` and rebuild"
            )
        }
        let signalLedger = self.signals
        (authoring, followUps) = AuthoringAssembly.authoring(
            registry: canvasRegistry, manager: manager, workingIslands: workingIslandDriver, signals: signalLedger,
            systemPrompt: AuthoringRunner.systemPrompt(openUIPrompt: openUIPrompt ?? ""),
            routes: AppAuthoringRoutes(), voice: voice)
        let speaking = voice
        authoring.spokenProgress = { reply in
            SpokenReplyCaption.progress(of: reply, conversation: speaking.conversation,
                                        playedSeconds: speaking.replyPlayedSeconds)
        }
        previewHandoffs = PreviewHandoffDriver(
            registry: canvasRegistry, supervisor: serveSupervisor,
            approvals: CommandApprovals(
                load: { UserDefaults.standard.stringArray(forKey: "servedPreviewApprovedCommands") ?? [] },
                save: { UserDefaults.standard.set($0, forKey: "servedPreviewApprovedCommands") }))
        loopNarrator = LoopNarrator(registry: canvasRegistry, makeDrawer: { CanvasDrawer(registry: $0, boardID: $1) })
        evidenceOpener = EvidenceOpener(registry: canvasRegistry)
        CodeOpenTarget.migrate()
        islandActions = IslandActionRouter(
            manager: manager, consents: consentWiring, evidence: evidenceOpener, narrator: loopNarrator,
            guesses: IslandGuessRecorder(registry: canvasRegistry, signals: signalLedger), followUps: followUps)
        reportDelivery = ReportDelivery(registry: canvasRegistry, reportStore: reportStore, consents: consentWiring)
        outcomeHandler = IslandOutcomeHandler(
            manager: manager, workingIslands: workingIslandDriver, registry: canvasRegistry,
            previewHandoffs: previewHandoffs, followUps: followUps, reportStore: reportStore,
            loops: loopNarrator, reports: reportDelivery)
        outcomeHandler.chatReplies = ResultChatReplyWriter(model: CollaborationHTTPModel(
            client: URLSessionHTTPClient(), route: { await CollaborationPresenter.lowEffortAuthoring() }))
        outcomeHandler.claudeSignInNeeded = { [weak self] label in
            guard let self else { return }
            ClaudeSignInNotice.shared.markNeeded()
            self.manager.notifications.ask(
                sessionLabel: label,
                detail: "Claude Code's sign-in expired. Sign in again, then retry.",
                actions: [SessionNotification.Action(title: "Sign in to Claude", value: "claude-sign-in")],
                kind: .error
            ) { _ in ClaudeSignInNotice.shared.startSignIn() }
        }
        dispatchService.host = self
        dispatchLauncher.host = self
        backgroundTasks.host = self
        browserTabOpener.host = self
        loopNarrator.voice = voice
        ReadAlong.driver = ReadAlongDriver(
            registry: canvasRegistry,
            activeBoardID: { [weak voice] in voice?.activeBoardID?() },
            loopWalking: { [weak loopNarrator, weak self] boardID in
                if self?.loopHoldsField(boardID: boardID) == true { return true }
                guard let loopNarrator else { return false }
                return loopNarrator.isWalking(boardID: boardID) || loopNarrator.narratingLoop?.boardID == boardID
            })
        installSourceTurnHook()
        followUps.quickSourceText = { [weak self] source, boardID in
            self?.quickSourceText(source, boardID: boardID)
        }
        followUps.quickSourceFigure = { boardID in AppModel.quickSourceFigure(boardID: boardID) }
        followUps.announceMilestone = { [weak voice] boardID, context in
            voice?.announceMilestone(boardID: boardID, context: context)
        }
        followUps.revealSection = { [weak self] boardID, islandID, anchor in
            _ = self?.canvasRegistry.coordinator(for: boardID)?.showRequested(Address(surface: islandID, part: anchor))
        }
        // Lands mid-conversation: takes the camera only when nothing else holds the view and the map is new.
        followUps.drawSketch = { [canvasRegistry, weak voice, weak loopNarrator, weak self] boardID, operations, walk in
            let drawer = CanvasDrawer(registry: canvasRegistry, boardID: boardID)
            Task { @MainActor in
                let created = operations.filter { $0.op == DrawOperation.createNode }.compactMap(\.id)
                let firstDraw = canvasRegistry.coordinator(for: boardID)?.drawsNone(of: created) ?? true
                let outcome = await drawer.draw(operations)
                Trace.line("sketch field drew board=\(boardID.uuidString.prefix(8)) ops=\(operations.count)"
                           + " wrote=\(outcome.wrote)")
                guard let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
                let busy = (voice?.isSpeaking ?? false) || loopNarrator?.narratingLoop?.boardID == boardID
                coordinator.placeBackgroundDrawing(coordinator.backgroundDrawingDecision(busy: busy, firstDraw: firstDraw))
                if outcome.wrote, !walk.isEmpty { await self?.adoptSketchWalk(walk, boardID: boardID) }
            }
        }
        followUps.boardBusy.speaking = { [weak voice] _ in voice?.isSpeaking ?? false }
        followUps.boardBusy.walking = { [weak self] boardID in
            guard let self else { return false }
            return self.loopNarrator.isWalking(boardID: boardID) || self.loopNarrator.narratingLoop?.boardID == boardID
        }
        followUps.sayLine = { [weak voice] _, line in
            Task { @MainActor in await voice?.speakNotice(line, urgency: .waitForPause) }
        }
        followUps.postIslandNotice = { [weak self] boardID, text, go in
            guard let self else { return }
            let label = self.boards.first { $0.id == boardID }?.name ?? "Board"
            self.manager.notifications.ask(sessionLabel: label, detail: text,
                                           actions: [SessionNotification.Action(title: "Go to island", value: "go-to-island")],
                                           kind: .notice, boardID: boardID) { _ in go() }
        }
        followUps.playingLoop = { [weak self] boardID in
            guard let loop = self?.loopNarrator.narratingLoop, loop.boardID == boardID else { return nil }
            return (loop.islandID, loop.statementID)
        }
        // Announcements wait while a walk plays on the board in view.
        voice.walkPlaying = { [weak self] in
            guard let self, let board = self.manager.selectedBoard?.id else { return false }
            return self.loopNarrator.isWalking(boardID: board)
        }
        evidenceOpener.host = self
        stagingFactory.boardFolder = { [weak manager] boardID in
            manager?.boards.first(where: { $0.id == boardID })?.cwd
        }
        stagingFactory.hasProject = { [weak manager] boardID in
            manager.map { !$0.hasNoProject(boardID: boardID) } ?? true
        }
        stagingFactory.changeStart = { [weak manager] boardID in
            manager?.boards.first(where: { $0.id == boardID })?.latestChangeRun?.startSHA
        }
        stagingFactory.codeOpener = { [weak self] boardID, path in
            guard let self, let board = self.manager.boards.first(where: { $0.id == boardID }) else { return false }
            let folder = URL(fileURLWithPath: board.cwd).standardizedFileURL.path
            if URL(fileURLWithPath: path).standardizedFileURL.path == folder,
               !self.diffOpensInSidePanel(board),
               await self.openChangeDiff(boardID: boardID) {
                return true
            }
            return await self.evidenceOpener.openCode(boardID: boardID, path: path, cwd: board.cwd)
        }
        stagingFactory.servedState = { [weak self] boardID, islandID, descriptor in
            self?.servedState(boardID: boardID, islandID: islandID, descriptor: descriptor)
        }
        stagingFactory.serveController = { [weak self] boardID, control, islandID in
            self?.controlServedIsland(boardID: boardID, control: control, islandID: islandID) ?? .failed
        }
        let changeMaps = ChangeMapDesk(builder: Self.changeMapBuilder, registry: canvasRegistry)
        changeMaps.boardFolder = { [weak manager] boardID in
            manager?.boards.first(where: { $0.id == boardID })?.cwd
        }
        changeMaps.ledgerStarted = { [weak manager] boardID, token, brief in
            guard let manager, let board = manager.boards.first(where: { $0.id == boardID }) else { return }
            manager.activityLedger.record(sessionID: board.sessionID, token: token, brief: brief)
        }
        changeMaps.ledgerFinished = { [weak manager] token in manager?.activityLedger.close(token: token) }
        changeMaps.openCode = { [weak self] boardID, path, line, worktree in
            await self?.evidenceOpener.openCode(boardID: boardID, path: path, line: line, cwd: worktree) ?? false
        }
        changeMaps.announce = { [weak self] boardID, context in
            self?.voice.announceMilestone(boardID: boardID, context: context)
        }
        stagingFactory.changeMaps = changeMaps
        // A walk is a step of the turn plan: gist, walk, then the held offer on its last frame.
        stagingFactory.loopWalker = { [weak self] boardID, section in
            guard let self else { return false }
            if self.loopNarrator.blocksWalk(boardID: boardID, island: section.island) {
                Trace.line("walk not restarted island=\(section.island) reason=walk already playing")
                return false
            }
            _ = PresentationSkillRegistry.shared.takeWalkOffer(walking: section.island)
            _ = PresentationSkillRegistry.shared.takeWalkPrelude(walking: section.island)
            self.loopNarrator.walk(boardID: boardID, island: section.island, anchor: section.anchor,
                                   scene: section.scene, continues: section.continues,
                                   startsOver: section.startsOver) {
                PresentationSkillRegistry.shared.takeWalkOffer(walking: section.island)
            }
            return true
        }
        stagingFactory.walkLineHeard = { [weak self] boardID, line in
            guard let self else { return }
            Task { await self.voice.recordWalkLine(line, boardID: boardID) }
        }
        // Only a walk that landed while a question held the floor comes here; a paused one is offered by its turn's plan.
        stagingFactory.walkPausedByTurn = { [weak self] boardID, root, _, _, landed in
            guard let self, landed else { return }
            Trace.line("walk continue offer held for the voice board=\(boardID.uuidString.prefix(8))"
                       + " root=\(root.traceName) reason=walk landed while a question held the floor")
            self.voice.announceMilestone(
                boardID: boardID, context: Self.landedWalkContext, walkOffer: true,
                offer: Decide.Offer(asked: "", kind: .continueWalk(root: root, step: 1)))
        }
        stagingFactory.walkStopper = { [weak self] boardID, reason in
            guard let self else { return }
            // A later plan of the same turn drops only the walk that turn queued; the held offer and a paused walk stay.
            if reason == LoopNarrator.supersededWalkReason {
                self.loopNarrator.dropQueuedWalk(boardID: boardID)
                return
            }
            if let island = PresentationSkillRegistry.shared.skillIsland(board: boardID) {
                _ = PresentationSkillRegistry.shared.takeWalkOffer(walking: island)
            }
            self.loopNarrator.stopWalk(boardID: boardID, reason: reason)
        }
        stagingFactory.nextTurnStaged = { [weak self] boardID, section, walks, stops in
            self?.loopNarrator.nextTurnStaged(boardID: boardID, section: section, walks: walks, stops: stops)
        }
        stagingFactory.skillTurnStaged = { [weak self] boardID, plan in
            guard let self else { return }
            if let walk = plan.packWalk {
                PresentationSkillRegistry.shared.notePackWalk(skill: walk.skill, subject: walk.subject, board: boardID)
            }
            // It never goes on by itself; a no to "continue with the walk?" ends it.
            let player = self.stagingFactory.walkPlayer(for: boardID)
            let store = self.walkRegistry.store(for: boardID)
            self.loopNarrator.answerStaged(boardID: boardID, plan: plan, resumeWhiteboard: { root in
                _ = await player.resume(root: root)
            }, endWhiteboard: { root, reason in
                await store.end(root: root, for: .localPerson, reason: reason)
            })
            if let island = plan.videoOfIsland {
                self.followUps.startIslandVideo(boardID: boardID, islandID: island)
            }
        }
        stagingFactory.agentRunStaged = { [weak self] boardID, plan, turn in
            guard let self, let step = plan.agentRun else { return }
            // Two asks in one sentence: the answer first, then the send.
            if let first = plan.agentRunFirst { self.applyAgentRunStep(first, boardID: boardID, turn: turn) }
            self.applyAgentRunStep(step, boardID: boardID, turn: turn)
        }
        stagingFactory.brainstormStaged = { [weak self] boardID, plan, turn in
            guard let self, let step = plan.brainstorm else { return }
            if let first = plan.brainstormFirst { self.applyBrainstormStep(first, boardID: boardID, turn: turn) }
            self.applyBrainstormStep(step, boardID: boardID, turn: turn)
            // The send offer is asked now; the refill this step started stays quiet while it waits (`TurnRecords`).
            if case .sendLoopBrief? = plan.offer?.kind {
                BrainstormStore.shared.update(board: boardID) { $0.sendOfferDue = false }
            }
        }
        stagingFactory.decisionStaged = { [weak self] boardID, plan, turn in
            guard let self, let step = plan.decision else { return }
            self.applyDecisionStep(step, boardID: boardID, turn: turn)
        }
        stagingFactory.mockupStaged = { [weak self] boardID, plan in
            guard let self, let mockup = plan.mockupRender else { return }
            self.renderTurnMockup(mockup, boardID: boardID)
        }
        DecisionStore.shared.setPauseHandler { [weak self] boardID in
            Task { @MainActor in self?.renderDecisionIsland(boardID: boardID) }
        }
        BrainstormStore.shared.setPauseHandler { [weak self] boardID in
            Task { @MainActor in self?.renderBrainstormIsland(boardID: boardID) }
        }
        AgentRunStore.shared.setPauseHandler { [weak self] boardID in
            Task { @MainActor in self?.renderAgentRunIsland(boardID: boardID) }
        }
        stagingFactory.pullRequestSizes = Self.changeMapBuilder
        DebugActivityLog.shared.start()
        TurnLedgerModel.shared.start()
        stagingFactory.guideTurn = { [weak self] boardID, words, source in
            await self?.guideTourV2.turn(boardID: boardID, words: words, source: source)
        }
        stagingFactory.guideActive = { [weak self] boardID in
            self?.guideTourV2.holdsWork(boardID) ?? false
        }
        stagingFactory.guideHoldsSideEffects = { [weak self] boardID in
            self?.guideTourV2.holdsSideEffects(boardID) ?? false
        }
        ControlPointerStore.install()
        stagingFactory.guideQuestion = { [weak self] boardID in self?.guideTourV2.question(boardID: boardID) }
        let scripts = whiteboardScripts
        stagingFactory.walkRecord = { boardID in scripts.record(board: boardID.uuidString) }
        stagingFactory.guideAnswer = { [weak self] boardID, answer in
            self?.guideTourV2.answer(boardID: boardID, answer) ?? false
        }
        stagingFactory.agentQuestion = { [weak self] boardID in
            self?.manager.lookups.openQuestions(boardID: boardID).first?.offer
        }
        stagingFactory.agentAnswer = { [weak self] questionID, item, answer in
            self?.manager.lookups.answerQuestion(questionID, item: item, with: answer, via: "voice") ?? false
        }
        voice.guideIdleClick = { [weak self] islandID, words in
            await self?.guideTourV2.idleClick(islandID: islandID, words: words) ?? false
        }
        voice.keepsConversationOnSelection = { [weak self] selected in
            self?.guideTourV2.keepsCall(selectedSessionID: selected) ?? false
        }
        voice.holdsIdleClock = { [weak self] in self?.guideTourV2.waitsOnReplay ?? false }
        // With a background run in flight or a paused walk, silence waits five minutes, not 60 s.
        voice.pendingWorkReason = { [weak self] in
            guard let self else { return nil }
            var reasons: [String] = []
            let open = self.manager.lookups.runs.filter { !$0.state.isTerminal }
            if !open.isEmpty { reasons.append("background run in flight runs=\(open.count)") }
            if let walk = self.loopNarrator.pausedWalkIsland { reasons.append("walk paused island=\(walk)") }
            if self.stagingFactory.holdsWhiteboardWalk { reasons.append("whiteboard walk paused") }
            return reasons.isEmpty ? nil : reasons.joined(separator: ", ")
        }
        voice.guidePrompt = { [prompts = guideTourV2.prompts] boardID in prompts.render(boardID) }
        voice.revealAnchor = { [weak self] boardID, islandID, anchor in
            self?.canvasRegistry.coordinator(for: boardID)?.hosts.existingHost(for: islandID)?
                .send(.revealAnchor(id: anchor))
        }
        reportDelivery.host = self
        reportDelivery.voice = voice
        reportDelivery.codeOpener = { [weak self] boardID, path in
            guard let self, let board = self.manager.boards.first(where: { $0.id == boardID }) else { return false }
            return await self.evidenceOpener.openCode(boardID: boardID, path: path, cwd: board.cwd)
        }
        outcomeHandler.host = self
        manager.lookups.resultCard = { [weak self] run in
            self?.agentRunBoardFeed.bind(run).flatMap { AgentRunStore.shared.session(board: $0) }.map(AppModel.agentRunIslandID)
        }
        pasteIntake.host = self
        pasteTray.observe(canvasRegistry)
        globalKey.host = self

        // A result stays on its board until the person shows or closes it.
        manager.notifications.onPosted = { [weak self] notification in
            guard let self else { return }
            // Questions with buttons post their own banner through `postSystemNotification`.
            guard notification.kind != .permission else { return }
            let delivery = self.voice.delivery(for: NotificationPolicy.Event(notification.kind),
                                               boardID: notification.boardID)
            if delivery.banner, let plan = SystemNotification.plan(for: notification) {
                self.systemNotifier.post(plan)
            }
            // Work no turn started has no record; its board card is all it keeps.
            if notification.kind == .completion, let runID = notification.runID,
               let op = TurnRecords.record(boundTo: runID)?.op {
                let how: TurnRecord.Delivery.How = delivery.speak ? .voice : delivery.banner ? .banner : .boardCard
                TurnRecords.delivered(op: op, how: how, runID: runID, line: notification.detail)
            }
        }
        voice.notifyPerson = { [weak self] boardID, kind, title, body in
            self?.manager.notifications.post(sessionLabel: title, kind: kind, detail: body, boardID: boardID)
        }
        SessionWiring.installCompletion(manager: manager, voice: voice)
        // Indexing waits for the embedder download.
        localModels.onInstalled = { [weak self] _ in self?.boardRetrieval?.index.resume() }
        if EmbedderLaunchPolicy.installsAtLaunch(retrievalEnabled: AppSettings.retrievalEnabled,
                                                 hasRetrievalIndex: boardRetrieval != nil,
                                                 state: localModels.state(for: GraniteEmbedder.spec)) {
            localModels.install(GraniteEmbedder.spec)
        }
        if AppSettings.retrievalEnabled, boardRetrieval != nil,
           AppSettings.boardRetrieval.rerankMode == .local {
            localModels.installIfMissing(ColbertReranker.spec)
        }
        // A restart opens the last open board. Must run before `installBoardIndex`.
        manager.restoreLastSelectedBoard()
        if GuideTourV2.savedCheckpoint != nil
            || AppSettings.shouldShowOnboarding(boardsExist: hasOwnBoards) {
            knowledgeBaseLaunchHold = true
            updateKnowledgeBaseHold()
        }
        SessionWiring.installBoardIndex(manager: manager, voice: voice, retrieval: boardRetrieval,
                                        keywords: AppRecognitionKeywords(),
                                        boardShown: { [weak self] onScreen in
            guard let self else { return }
            let players = self.stagingFactory.walkPlayers(except: onScreen)
            let narrator = self.loopNarrator
            Task {
                for player in players { await player.stop() }
                await narrator.boardLeft(onScreen: onScreen)
            }
        })
        voice.canvasRegistry = canvasRegistry
        voice.boardContextProvider = boardContextProvider
        SessionWiring.installBoardContext(boardContextProvider, staging: stagingFactory,
                                          whiteboardProcess: whiteboardProcess, registry: canvasRegistry,
                                          runs: manager)
        SessionWiring.install(manager: manager, voice: voice, dispatch: dispatchService, transfers: self)
        dispatchService.presentBrief = { [weak self] session, confirmed, verb in
            self?.presentEditableBrief(session: session, confirmed: confirmed, verb: verb) ?? false
        }
        dispatchService.briefReviewPolicy = { DevModeStore.shared.effective.briefReview }
        dispatchService.approveFocusedBrief = { [weak self] session in
            self?.approveFocusedBrief(for: session) ?? false
        }
        manager.canvasRegistry = canvasRegistry
        if AppSettings.syncBoardsToCloud { installBoardCloudSync() }
        let supervisor = serveSupervisor
        manager.releaseServedPreviews = { supervisor.releaseAll(boardID: $0) }
        installSlideCommentWatchers()
        installSlides()
        installBriefReaders()
        VoiceSeamWiring.install(on: voice, VoiceSeamTargets(
            manager: manager, dispatch: dispatchService, backgroundTasks: backgroundTasks, browserTabs: browserTabOpener,
            narrator: loopNarrator, presenter: voiceTurns, staging: stagingFactory, signals: signals,
            keywords: AppRecognitionKeywords()))
        let recorded = voice.onTurnRecorded
        voice.onTurnRecorded = { [weak self] scope, replied in
            recorded?(scope, replied)
            self?.guideTourV2.turnRecorded(scope, replied: replied)
            if replied, let boardID = scope.boardID, ChatReplayBoards.shared.isReplaying(boardID) {
                ChatReplayBoards.shared.noteReply(board: boardID)
            }
        }
        // Nothing is dispatched during the guide tour; this catches plans that bypass `Decide.plan`.
        if voice.lookupDispatcher == nil { Trace.line("lookup dispatcher missing at install: dispatch wrapper not set") }
        if let dispatcher = voice.lookupDispatcher {
            voice.lookupDispatcher = { [weak self] session, confirmed, verb in
                let op = confirmed.operationID?.uuidString ?? "none"
                // A replayed chat's work starts at once and is answered from the recording; no agent starts.
                if let self, let board = self.manager.boards.first(where: {
                    self.manager.session(for: $0)?.sessionID == session.sessionID
                }), ChatReplayBoards.shared.isReplaying(board.id) {
                    Trace.line("lookup dispatcher branch=chat_replay op=\(op)")
                    var pending = PendingDispatchBrief(confirmed)
                    pending.lane = self.voice.lineLane ?? .typed
                    self.dispatchLauncher.launch(
                        session: session, pending: pending, verb: verb,
                        choice: AppSettings.current.dispatchDefaults(for: verb), named: false, source: "chat replay")
                    return .sent
                }
                if let self, let board = self.manager.boards.first(where: {
                    self.manager.session(for: $0)?.sessionID == session.sessionID
                }), self.guideTourV2.holdsWork(board.id) {
                    // During feature segments only an explicit new task goes out; the tour holds its result.
                    if self.guideTourV2.releasesWork(board.id) {
                        Trace.line("lookup dispatcher branch=guide_tour_release op=\(op)")
                        let before = Set(self.manager.lookups.runs.map(\.id))
                        let disposition = try await dispatcher(session, confirmed, verb)
                        self.guideTourV2.workReleased(boardID: board.id, brief: confirmed.brief, runsBefore: before)
                        return disposition
                    }
                    Trace.line("guide tour held a dispatch board=\(board.id.uuidString.prefix(8)) "
                               + "brief=\(confirmed.brief.prefix(60))")
                    return .sentToOpenTask
                }
                Trace.line("lookup dispatcher branch=normal op=\(op) self=\(self == nil ? "gone" : "live")")
                return try await dispatcher(session, confirmed, verb)
            }
        }
        voice.boardName = { [weak manager] id in manager?.boards.first { $0.id == id }?.name }
        voice.boardStorage = makeMacBoardStorage()
        voice.boardRuns = MacBoardRunHost(
            runEvents: manager.lookups,
            summary: { [weak manager] boardID in
                guard let manager, let board = manager.boards.first(where: { $0.id == boardID }) else { return nil }
                return manager.inFlightSummary(for: board.sessionID)
            },
            stage: { [weak self] boardID, lane, history in
                // The same session resolution as the Mac's typed path; it exists for every board the Mac has.
                guard let self, let board = self.manager.boards.first(where: { $0.id == boardID }),
                      let session = self.manager.session(for: board) else {
                    AppModel.trace("shared-core: dispatch refused board=\(boardID.uuidString.prefix(8)) reason=not a Mac board")
                    return nil
                }
                return self.voice.boardDispatchStage(session: session, lane: lane, boardID: boardID, history: history)
            })
        let followUps = followUps
        islandActions.followUp = { [weak voice] boardID, islandID, action in
            guard voice?.heldElsewhere.contains(boardID) != true else { return }
            Task { await followUps.islandAction(boardID: boardID, islandID: islandID, action: action) }
        }
        _ = boardEvents
        wireTaskOutputs()
        // Order matters: handler, then iteration loop, then workflow runner.
        manager.lookups.addObserver(outcomeHandler)
        authoring.addObserver(outcomeHandler)
        // After the handler, so an answered iteration is on the board before the next starts.
        manager.lookups.addObserver(iterationLoop)
        outcomeHandler.iterations = iterationLoop
        dispatchLauncher.iterationLoop = iterationLoop
        manager.lookups.addObserver(workflowRunner)
        outcomeHandler.workflows = workflowRunner
        let runner = workflowRunner
        workingIslands.workflowStep = { [weak runner] run in runner?.stepIsland(for: run) }
        authoring.workingMemory = workingMemoryCacheWriter
        authoring.boardRetrieval = boardRetrieval?.index
        AuthoringAssembly.installKnowledgeSummary(on: authoring, memoryStore: voice.memoryStore)
        systemNotifier.onOpen = { [weak self] sessionID in
            guard let self else { return }
            if let board = self.manager.boards.first(where: { $0.id.uuidString == sessionID }) {
                self.manager.selectedSessionID = board.id.uuidString
                self.showWhatNeedsThePerson(boardID: board.id)
            } else {
                self.manager.bringForward(sessionID: sessionID)
            }
        }
        systemNotifier.trace = { AppModel.trace($0) }

        manager.applyVoiceTuning(AppSettings.current)

        hotkey.onActivate = { [weak self] in
            PermissionAsks.shared.callKeyUsed()
            self?.globalKey.activate()
        }
        wireWisprMode()
        let asks = PermissionAsks.shared
        asks.callKeyEnabled = { [weak self] in self?.hotkey.isEnabled ?? false }
        asks.callKeyName = { [weak self] in self?.hotkey.key == .control ? "Control" : "Option" }
        asks.notificationsChanged = { [weak self] in self?.systemNotifier.refreshAuthorization() }
        asks.granted = { [weak self] kind in
            switch kind {
            case .accessibility:
                self?.hotkey.refreshTrust()
                self?.wisprMode.refreshTrust()
            case .notifications: self?.systemNotifier.refreshAuthorization()
            case .microphone, .screenRecording: break
            }
        }
        manager.lookups.addObserver(backgroundAskObserver)
        agentRunBoardFeed.app = self
        manager.lookups.addObserver(agentRunBoardFeed)
        AgentRunStore.shared.setWorkReader { [weak self] id in self?.manager.lookups.runs.first { $0.id == id } }
        cameraRouter.onRefusal = { [weak self] reason in self?.hud.showRefusal(reason) }
        cameraRouter.currentCanvas = { [weak self] in
            guard let self, let board = self.manager.selectedBoard,
                  let coordinator = self.canvasRegistry.coordinator(for: board.id) else { return nil }
            return (board.id, coordinator)
        }

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hotkey.refreshTrust()
                self?.wisprMode.refreshTrust()
                self?.systemNotifier.refreshAuthorization()
            }
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            keyObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let window = MainActor.assumeIsolated { [object = note.object as? NSWindow] in object.map { " window=\(type(of: $0)) title=\"\($0.title)\"" } ?? "" }
                Trace.line("app key \(note.name.rawValue)\(window)")
            })
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let sleptAt = Mutex<Date?>(nil)
        keyObservers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            sleptAt.withLock { $0 = Date() }
            Trace.line("system will sleep")
        })
        keyObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            let since = sleptAt.withLock { at -> Date? in defer { at = nil }; return at }
            Trace.line("system woke slept_s=\(since.map { String(Int(Date().timeIntervalSince($0).rounded())) } ?? "unknown")")
        })
        wireEvents()
        wireConsent()
        wireAsks()
        // After the consent wiring: the lane wraps its permission answer.
        browserLane.install()
        let lane = browserLane
        manager.browserToolsForBoard = { lane.endpoint(for: $0) }
        voice.browserTabs = lane
        lane.voiceStepFailed = { [weak self] line in
            self?.speakAside(for: nil, lane: nil, as: .aside, line)
        }
    }

    /// Keeps the block observer alive for the process lifetime.
    private var activationObserver: (any NSObjectProtocol)?
    private var keyObservers: [any NSObjectProtocol] = []

    /// Held here because run observers are held weakly.
    private let backgroundAskObserver = BackgroundRunAskObserver()
    let agentRunBoardFeed = AgentRunBoardFeed()

    /// A question the person left unanswered before a quit is asked again when its
    /// board opens; it stays the same open ask. Call after `TurnRecords.restore`. It is shown on screen, and
    /// also spoken when a call can speak on that board.
    func remindOpenWait(boardID: UUID) {
        guard remindedWaits.insert(boardID).inserted, let record = TurnRecords.waiting(boardID: boardID),
              let offer = record.waitsOn.offer else { return }
        let delivery = voice.delivery(for: .needsYou, boardID: boardID)
        let speaks = delivery.speak && voice.presence(for: boardID) == .callOnBoard
        Self.trace("turn wait reminded board=\(boardID.uuidString.prefix(8)) op=\(record.op.uuidString.prefix(8))"
                   + " kind=\(offer.kind.traceName) speaks=\(speaks)")
        systemNotifier.post(SystemNotification.waitingQuestion(board: voice.boardName?(boardID) ?? "A board",
                                                               asked: offer.asked, ask: openAsks(board: boardID).last,
                                                               boardID: boardID,
                                                               op: record.op))
        guard speaks else { return }
        // An agent's question is read fresh from its run each turn and shown on its island (`reshowQuestions`).
        let held: Decide.Offer? = if case .agentQuestion = offer.kind { nil } else { offer }
        voice.announceMilestone(boardID: boardID, context: "Before Bicycle closed, the person was asked \""
                                + offer.asked + "\" and did not answer. Ask it again.", offer: held, needsAnswers: 1)
    }

    // MARK: - Tracing (kept here for `VoiceModel` and friends, delegated)

    nonisolated static var tracing: Bool { Trace.isEnabled }
    nonisolated static func trace(_ message: String) { Trace.line(message) }

    // MARK: - Forwarding (state the views read, and the bindings they write)

    var selectedSessionID: String? {
        get { manager.selectedSessionID }
        set { manager.selectedSessionID = newValue }
    }
    var selectedSession: AgentSession? { manager.selectedSession }
    var brief: String {
        get { manager.brief }
        set { manager.brief = newValue }
    }
    var isSending: Bool { manager.isSending }
    var canSend: Bool { manager.canSend }
    var log: [LogEntry] { manager.log }
    var outcomes: OutcomeCoordinator { manager.outcomes }
    var notifications: NotificationStore { manager.notifications }
    var hookStatus: StopHookInstaller.Status { manager.hookStatus }
    var hookMessage: String? { manager.hookMessage }
    /// The model cache can be believed `LaunchGuard.settleDelay` after the speech models load.
    func scheduleLaunchSettled() {
        guard let launchGuard else { return }
        Task {
            try? await Task.sleep(for: .seconds(LaunchGuard.settleDelay))
            launchGuard.markSettled()
            AppModel.trace("launch guard: settled; the model cache can be believed")
        }
    }

    func noteCleanQuit() {
        launchGuard?.markSettled()
        AgentRunStore.shared.flush()
        BrainstormStore.shared.flush()
        DecisionStore.shared.flush()
    }

    func reloadVoiceTuning() {
        voice.reloadVoiceTuning()
        manager.applyVoiceTuning(AppSettings.current)
    }

    func confirmLookupDispatch(choice: DispatchChoice, operationID: UUID? = nil) {
        dispatchLauncher.confirmLookupDispatch(choice: choice, operationID: operationID)
    }

    func cancelLookupDispatch() { dispatchLauncher.cancelLookupDispatch() }

    func recordTransfer(
        lane: VoiceDebugSnapshot.Transfer.Lane,
        source: String,
        destination: String,
        fields: [(String, String)]
    ) {
        voice.recordDebugTransfer(.init(
            lane: lane,
            source: source,
            destination: destination,
            fields: fields.map { .init(name: $0.0, value: VoiceDebugSnapshot.clip($0.1)) },
            timestamp: Date()
        ))
    }

    var codeOpenTarget: CodeOpenTarget { CodeOpenTarget.current() }

    func islandAction(boardID: UUID, islandID: String, action: IslandAction) {
        if agentRunBoardFeed.control(boardID: boardID, islandID: islandID, action: action) { return }
        if let address = ShowPress.read(action.message) {
            let moved = canvasRegistry.coordinator(for: boardID)?.showRequested(address, reason: "show_press") ?? false
            Self.trace("show press id=\(islandID) to=\(address.surface) part=\(address.part ?? "-") moved=\(moved)")
            return
        }
        if loopDraft(boardID: boardID, islandID: islandID, action: action) { return }
        islandActions.islandAction(boardID: boardID, islandID: islandID, action: action)
    }

    func narratedDocumentDidChange(boardID: UUID) {
        loopNarrator.narratedDocumentDidChange(boardID: boardID)
    }

    nonisolated func islandSelection(boardID: UUID) -> (anchor: IslandDocument.Anchor, text: String?)? {
        canvasRegistry.islandSelection(for: boardID)
    }

    nonisolated func sketchSelection(boardID: UUID) -> [SketchSelection] {
        canvasRegistry.sketchSelection(for: boardID)
    }

    // MARK: - Paste

    nonisolated func pastedItem(boardID: UUID) -> PastedItem? {
        canvasRegistry.pastedItem(for: boardID)
    }

    nonisolated func pastedItems(boardID: UUID) -> [PastedItem] {
        canvasRegistry.pastedItems(for: boardID)
    }

    func paste(boardID: UUID) {
        WisprLog.line("paste reached board wispr=\(wisprMode.isEnabled) dictating=\(wisprMode.isDictating)")
        // Wispr mode: a paste while Wispr's key is held or just released is the person's turn, not a clipboard paste.
        if wisprMode.isEnabled, let text = DictationPaste.dictatedText() {
            if let app = DictationPaste.dictationApp(posting: NSApp.currentEvent) {
                takeDictatedTurn(text, from: app.localizedName ?? "dictation", boardID: boardID)
                return
            }
            if wisprMode.isDictating {
                WisprLog.line("paste taken by key timing, sender unknown")
                takeDictatedTurn(text, from: "Wispr Flow", boardID: boardID)
                return
            }
        }
        if wisprMode.isEnabled { WisprLog.line("paste went to the board as a note") }
        pasteIntake.paste(boardID: boardID)
    }

    /// The bytes, not the URL, are handed on so the board survives the original file moving.
    func dropImage(at url: URL, boardID: UUID) {
        if url.pathExtension.lowercased() == "pdf" {
            addDocument(at: url, boardID: boardID)
            return
        }
        guard let image = AppKitSurfaces.readImageFile(at: url) else {
            hud.showRefusal("Couldn’t read that image file.")
            return
        }
        pasteIntake.addImage(image, boardID: boardID)
    }

    func isTalking(boardID: UUID) -> Bool {
        manager.isTalking(boardID: boardID, conversationIsLive: voice.conversation.status == .live,
                          conversationSessionID: voice.conversationSessionID)
    }

    var completionDetectionEnabled: Bool { manager.completionDetectionEnabled }
    var eventLogBytes: Int { manager.eventLogBytes }
    var archiveSessions: [(sessionID: String, name: String, latest: Date)] { manager.archiveSessions }

    var boards: [Board] { manager.boards }
    /// Ignores the seeded docs board, which exists from launch.
    var hasOwnBoards: Bool {
        let docs = BicycleDocsBoard.boardID
        return manager.boards.contains { $0.id != docs }
    }

    /// No knowledge-base run while onboarding or a guide tour runs: on an 8 GB Mac it hit memory pressure.
    func updateKnowledgeBaseHold() {
        let hold = knowledgeBaseLaunchHold || OnboardingPanel.shared.isShowing
            || guideTourV2.isRunning
        guard hold != knowledgeBaseHeld else { return }
        knowledgeBaseHeld = hold
        knowledgeBaseHoldEpoch += 1
        manager.kbScheduler?.setHeld(hold)
        guard hold else { return }
        // A tour left partway never ends on its own; after this long the knowledge base runs anyway.
        let epoch = knowledgeBaseHoldEpoch
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.knowledgeBaseHoldLimit) { [weak self] in
            guard let self, self.knowledgeBaseHeld, self.knowledgeBaseHoldEpoch == epoch else { return }
            Trace.line("[canvas memory] kb run hold lifted after \(Int(Self.knowledgeBaseHoldLimit))s")
            self.knowledgeBaseHeld = false
            self.knowledgeBaseHoldEpoch += 1
            self.manager.kbScheduler?.setHeld(false)
        }
    }

    func endKnowledgeBaseLaunchHold() {
        guard knowledgeBaseLaunchHold else { return }
        knowledgeBaseLaunchHold = false
        updateKnowledgeBaseHold()
    }

    static let knowledgeBaseHoldLimit: TimeInterval = 20 * 60
    var selectedBoard: Board? { manager.selectedBoard }
    var resolvedSelectionID: String? { manager.resolvedSelectionID }
    func session(for board: Board) -> AgentSession? { manager.session(for: board) }
    func deleteBoard(_ board: Board) {
        manager.deleteBoard(board)
        BoardTerminals.shared.remove(boardID: board.id)
    }
    func setBoardArchived(_ archived: Bool, _ board: Board) { manager.setArchived(archived, board: board) }
    func duplicateBoard(_ board: Board) {
        ProductAnalytics.shared.boardCreated(manager.duplicateBoard(board), source: "duplicate")
    }
    @discardableResult
    func createBoard(name: String, cwd: String, target: Board.Target, source: String = "other",
                     resuming resumed: ResumedSession? = nil, introduction: String? = nil,
                     selects: Bool = true) -> Board {
        let board = manager.createBoard(name: name, cwd: cwd, target: target, resuming: resumed,
                                        introduction: introduction, selects: selects)
        ProductAnalytics.shared.boardCreated(board, source: source)
        return board
    }
    @discardableResult
    func createBoard(resuming session: RecentAgentSession, source: String,
                     introduction: String? = nil) async -> Board {
        let resumed = await OffPool.run { ResumedSession.read(session) }
        let board = Board.headless(name: String(session.title.prefix(60)), cwd: session.cwd, agent: session.harness)
        let created = createBoard(name: board.name, cwd: board.cwd, target: board.target, source: source,
                                  resuming: resumed, introduction: introduction)
        await showLastTurn(of: resumed, on: created.id)
        return created
    }

    /// The canvas registers once the board is on screen, so this waits for it, briefly.
    private func showLastTurn(of resumed: ResumedSession, on boardID: UUID) async {
        let blocks = resumed.lastTurnBlocks
        guard !blocks.isEmpty else { return }
        for _ in 0..<50 {
            if let coordinator = canvasRegistry.coordinator(for: boardID) {
                _ = coordinator.mintEditable(kind: .note, title: "Where you left off", blocks: blocks,
                                             cause: "resume")
                Trace.line("board resume last turn shown board=\(boardID.uuidString.prefix(8)) blocks=\(blocks.count)")
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        Trace.line("board resume last turn not shown board=\(boardID.uuidString.prefix(8)): no canvas")
    }
    @discardableResult
    func createBoard(inFolder cwd: String, source: String = "folder_plus", introduction: String? = nil) -> Board {
        let board = manager.createBoard(inFolder: cwd, agent: AppSettings.baseHarness, introduction: introduction)
        ProductAnalytics.shared.boardCreated(board, source: source)
        return board
    }

    @discardableResult
    func createNewBoard(source: String = "sidebar_new_board", introduction: String? = nil) -> Board {
        createBoard(inFolder: lastFolder(), source: source, introduction: introduction)
    }

    func newBoardFromSidebar() {
        if guideTourV2.newBoardFromSidebar() { return }
        createNewBoard()
    }

    @discardableResult
    func createBoardInLastFolder() -> Board {
        let board = manager.createBoard(inFolder: lastFolder(), agent: AppSettings.baseHarness)
        ProductAnalytics.shared.boardCreated(board, source: "new_board")
        selectedSessionID = board.id.uuidString
        return board
    }

    func lastFolder() -> String {
        let exists = { (path: String) in
            var isDir: ObjCBool = false
            return !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        let recent = boards.sorted { $0.lastActivity > $1.lastActivity }.map(\.cwd)
        return ([selectedSession?.cwd ?? ""] + recent).first(where: exists) ?? Self.defaultWorkspace()
    }

    /// Never a folder in Documents: making one makes macOS ask for Documents access.
    static func defaultWorkspace() -> String {
        let url = SupportDirectories.defaultWorkspaceDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    func start() {
        manager.boardsSkippedBySelectionFallback = BicycleDocsBoard.boardID.map { [$0] } ?? []
        manager.start()
        // Questions do not survive a relaunch: their request ids are gone.
        manager.notifications.restore(
            from: SupportDirectories.supportDirectory.appendingPathComponent("board-run-status.json"),
            boards: Set(manager.boards.map(\.id)))
        manager.restoreAllBoardActivityInBackground()
        // Every install gets the docs board once, in the sidebar, not opened.
        BicycleDocsBoard.seedIfNeeded(self)
        manager.boardsSkippedBySelectionFallback = BicycleDocsBoard.boardID.map { [$0] } ?? []
        // Posted as a note, not an error: the run keeps working.
        PrivacyPromptNotices.shared.start { [weak self] boardID, text in
            guard let self else { return }
            let label = boardID.flatMap { id in self.boards.first { $0.id == id }?.name } ?? "Privacy"
            self.manager.notifications.post(sessionLabel: label, kind: .notice, detail: text, boardID: boardID)
        }
        // Launch asks for no permission; each is asked when first needed.
        systemNotifier.start { [weak self] explanation in
            self?.manager.noteStartupIssue("macOS notifications are off", explanation)
        }
        hotkey.start()
        wisprMode.start()
        voice.warmSelectedVoice()
        if PermissionProbe.isRequested() {
            PermissionProbe.raise(on: manager)
        }
    }

    func send() { manager.send() }
    func isAwaiting(_ session: AgentSession) -> Bool { manager.isAwaiting(session) }
    func retryOutcome(_ card: OutcomeCard) { manager.retryOutcome(card) }
    func refreshEventLogSize() { manager.refreshEventLogSize() }
    func clearEventLog() { manager.clearEventLog() }
    func installHook() { manager.installHook() }
    func uninstallHook() { manager.uninstallHook() }

    // MARK: - Completion-detection toggle (the consent gate is AppKit)

    /// Turning it on asks before Canvas edits ~/.claude/settings.json.
    func setCompletionDetection(_ enabled: Bool) {
        completionToggle.set(enabled, confirm: { AppKitSurfaces.askAutomaticInstall() },
                             prepareManualInstall: { prepareManualInstall() })
    }

    /// Puts the instructions on the clipboard so Canvas never writes settings.json itself.
    func prepareManualInstall() {
        guard let text = manager.prepareManualInstall() else { return }
        AppKitSurfaces.copyToClipboard(text)
    }

    // MARK: - Finder reveals (pure AppKit)

    func revealSettingsBackups() { AppKitSurfaces.revealSettingsBackups() }
    func revealSupportDirectory() { AppKitSurfaces.revealSupportDirectory() }

    var settingsBackupCount: Int { StopHookInstaller.settingsBackups().count }

}

extension AppModel {
    /// Idempotent per board.
    func observeBoardEvents(on boardID: UUID) {
        canvasRegistry.addObserver(boardEvents, board: boardID)
        canvasRegistry.coordinator(for: boardID)?.onBriefRequested = { [weak self] words in
            self?.openRequestedBrief(words, boardID: boardID) ?? (nil, nil)
        }
        observeWorkflows(on: boardID)
        canvasRegistry.coordinator(for: boardID)?.onDocumentAction = { [weak self] id, action in
            self?.performBriefAction(id, action: action, boardID: boardID)
        }
        canvasRegistry.coordinator(for: boardID)?.onChangeUndone = { [weak self] id, _, version in
            self?.notifyBriefUndo(id, version: version, boardID: boardID)
        }
        canvasRegistry.coordinator(for: boardID)?.stripText = { [weak self] section in
            MainActor.assumeIsolated {
                self?.voice.conversation.status == .live ? "Voice goes into: \(section)" : nil
            }
        }
        if let coordinator = canvasRegistry.coordinator(for: boardID) {
            ServedPreviewLifetime.wire(coordinator, supervisor: serveSupervisor)
            servedAutoStart.watch(coordinator)
        }
        BicycleDocsBoard.canvasOpened(self, boardID: boardID)
    }

    func installSlideCommentWatchers() {
        serveSupervisor.onUnitStarted = { [weak self] key, kind in
            guard let self, kind == .openSlide else { return }
            self.slideCommentWatchers.removeValue(forKey: key)?.stop()
            let watcher = SlideCommentWatcher(folder: URL(fileURLWithPath: key.folder)) { [weak self] comments in
                // The watcher calls back on its private queue.
                Task { @MainActor [weak self] in self?.slideCommentsChanged(comments, key: key) }
            }
            self.slideCommentWatchers[key] = watcher
            watcher.start()
        }
        serveSupervisor.onUnitForgotten = { [weak self] key in
            self?.slideCommentWatchers.removeValue(forKey: key)?.stop()
        }
    }

    private func slideCommentsChanged(_ comments: [SlideComment], key: ServeKey) {
        // A callback that lands after the unit was forgotten is dropped.
        guard slideCommentWatchers[key] != nil,
              let boardID = serveSupervisor.holders(key).map(\.boardID)
                  .sorted(by: { $0.uuidString < $1.uuidString }).first
        else { return }
        slideCommentOffers.commentsChanged(comments, deck: URL(fileURLWithPath: key.folder), boardID: boardID)
    }

    private func makeSlideCommentOffers() -> SlideCommentOffers {
        SlideCommentOffers(
            post: { [weak self] deck, label, detail, onApply in
                self?.slideApplies[SlidesSetup.key(deck.path)] = onApply
                Trace.line("slides comments offered deck=\(deck.path) \(detail)")
            },
            dispatch: { [weak self] boardID, deck, words in
                guard let self else { return }
                self.manager.run(BoardJob(boardID: boardID, words: words), slides: self.slidesRoute(folder: deck.path))
            })
    }
}

// MARK: - The moved bodies' hosts

extension AppModel: DispatchHost, DispatchLaunchHost {
    var settings: VoiceTuningSettings { AppSettings.current }
    var lineLane: TurnLane? {
        get { voice.lineLane }
        set { voice.lineLane = newValue }
    }

    func speakAside(for session: AgentSession?, lane: TurnLane?, as kind: SpeechKind, _ line: String) {
        voice.speakAside(for: session, lane: lane, as: kind, line)
    }

    /// No scripted spoken lines. One line per turn's dispatches; the neutral brief line when the model is late.
    func speakVoiceHandOff(for session: AgentSession, lane: TurnLane?, op: UUID, runID: UUID, brief: String) {
        if pendingHandOffs[op] != nil {
            pendingHandOffs[op]?.briefs.append(brief)
            pendingHandOffs[op]?.runs.append(runID)
            return
        }
        pendingHandOffs[op] = (briefs: [brief], runs: [runID])
        let lane = lane ?? voice.lineLane ?? .spoken
        let heard = voice.hearingEpoch
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.handOffGather)
            guard let self, let gathered = self.pendingHandOffs.removeValue(forKey: op) else { return }
            let worded = await Self.composeHandOff(Self.voiceHandOffInstructions(requests: gathered.briefs),
                                                   limit: Self.handOffLimit)
            let tag = op.uuidString.prefix(8).lowercased()
            if self.voice.hearingEpoch != heard {
                Trace.line("voice hand-off not said op=\(tag) reason=the person started a turn")
                return
            }
            let open = gathered.runs.filter { id in
                self.manager.lookups.runs.first(where: { $0.id == id })?.state.isTerminal != true
            }
            if open.isEmpty {
                Trace.line("voice hand-off not said op=\(tag) reason=the result already arrived")
                return
            }
            Trace.line("voice hand-off op=\(tag) worded=\(worded == nil ? "no" : "yes") dispatches=\(gathered.briefs.count)")
            self.voice.speakAside(for: session, lane: lane, as: .aside,
                                  worded ?? HandOffLine.neutralLine(briefs: gathered.briefs))
        }
    }

    static let handOffGather: Duration = .milliseconds(400)
    static let handOffLimit: Duration = .seconds(4)

    /// The limit is hard: the model call is cancelled and not waited for.
    static func composeHandOff(_ instructions: String, limit: Duration) async -> String? {
        let first = FirstOf<String?>()
        let compose = Task { await GuideLineComposer.line(instructions: instructions, message: "Say it now.",
                                                          timeout: limit) }
        return await withCheckedContinuation { continuation in
            first.set(continuation)
            Task { first.resume(await compose.value) }
            Task {
                try? await Task.sleep(for: limit)
                compose.cancel()
                first.resume(nil)
            }
        }
    }

    nonisolated static func voiceHandOffInstructions(requests: [String]) -> String {
        "You are the voice of Bicycle, speaking aloud on a live voice call. The person just asked for some work, "
            + "and agents have now started on it in the background. Goal: in one short sentence of your own, "
            + "say what you sent them to do, all of it in that one sentence, and that you will report back when "
            + "it is done. Do not name a model, a harness or a route. Do not claim any result.\n"
            + requests.enumerated().map { "Request \($0.offset + 1): " + String($0.element.prefix(400)) }
                .joined(separator: "\n") + "\n"
            + "Use plain spoken English. No list, no markdown, no quotation marks. Reply with only the words to say."
    }

    func resolveDispatch(session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb,
                                  fallback: DispatchChoice, request: BackgroundRouteRequest,
                                  pendingOperationID: UUID?) {
        dispatchLauncher.resolveLookupDispatch(session: session, pending: pending, verb: verb,
                                                        fallback: fallback, request: request,
                                                        pendingOperationID: pendingOperationID)
    }

    func completeHeldDispatch(session: AgentSession, pending: PendingDispatchBrief,
                              route: BackgroundRoutePreference) {
        dispatchLauncher.completeHeldDispatch(session: session, pending: pending, route: route)
    }

    func resolveBackgroundRoute(brief: String, verb: LookupVerb, fallback: DispatchChoice,
                                request: BackgroundRouteRequest, cwd: String) async
        -> (choice: DispatchChoice, source: String) {
        let resolution = await JevBackgroundModelRouter.resolve(
            brief: brief, verb: verb, fallback: fallback, request: request, cwd: cwd)
        return (resolution.choice, resolution.source)
    }

    func preferredBackgroundModel(for familyID: String) -> String {
        AppSettings.preferredBackgroundModel(for: familyID)
    }

    func dispatchSheetChanged() { voice.dispatchSheetScope = dispatchService.sheetScope }

    func routeQuestionHeldChanged(_ held: Bool) { voice.routeQuestionHeld = held }
}

extension AppModel: IslandOutcomeHost {
    func noteJob(_ jobID: UUID, startedBy run: WorkRun) {
        voice.noteJob(jobID, startedBy: run)
    }

    func takeQuietCancel(_ runID: UUID) -> Bool { backgroundTasks.takeQuietCancel(runID) }

    func takeReroutedDestination(_ runID: UUID) -> String? { dispatchLauncher.takeReroutedDestination(runID) }

    func announceLookupCancelled(_ run: WorkRun, reroutedTo: String?) async {
        let receiptGiven = backgroundTasks.takeSpokenCancel(run.id)
        await voice.announceLookupCancelled(run, reroutedTo: reroutedTo, receiptGiven: receiptGiven,
                                            label: manager.taskLabel(forRun: run))
    }
}

extension AppModel: EvidenceOpenerHost {
    func openExternally(_ url: URL) { NSWorkspace.shared.open(url) }

    func px0URL(for path: String, lines: ClosedRange<Int>?, cwd: String, boardID: UUID) async -> URL? {
        await px0Servers.url(for: path, lines: lines, cwd: cwd, boardID: boardID)
    }
}

extension AppModel: PasteIntakeHost {
    func clipboard() -> PasteClassifier.Pasteboard { AppKitSurfaces.readClipboard() }

    func showRefusal(_ reason: String) { hud.showRefusal(reason) }

    func skillOwnsPaste(_ item: PastedItem) -> Bool {
        item.kind == .link && PullRequestRef.first(in: item.text) != nil
            && PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.pullRequestSubject) != nil
    }

    func updatePastedItem(_ item: PastedItem, for boardID: UUID) {
        canvasRegistry.updatePastedItem(item, for: boardID)
        // Starts the size fetch now so Jev has it when the person says what to do.
        if item.kind == .link, let pr = PullRequestRef.first(in: item.text) {
            Task.detached { _ = await Self.changeMapBuilder.pullRequestSize(pr, waitingAtMost: .zero) }
            PresentationSkillRegistry.shared.setLocalChange(nil, board: boardID)
            let prSkill = PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.pullRequestSubject)
            // The change map is computed now and goes on the board only when asked for.
            stagingFactory.changeMaps?.prepareOnPaste(pr, boardID: boardID, card: item.islandID)
            // One background call fills the code-change plan from the paste.
            startPastePlan(pr, boardID: boardID, cardIsland: item.islandID)
            pasteOpener.pasted(pr, board: boardID)
            let skills = PresentationSkillRegistry.shared
            if skills.boardContext(boardID) == nil, let skill = prSkill {
                skills.setBoardContext(skill, plan: nil, board: boardID)
            }
            skills.setSubject(PresentationSkill.subjectKey(pullRequest: pr.shortName), board: boardID)
        }
        if item.kind == .link, PullRequestRef.first(in: item.text) == nil {
            startReadingArticle(item, boardID: boardID)
        }
        startReadingPastedPullRequest(item)
    }

    func openPastedPreview(_ item: PastedItem, url: URL, trust: PreviewTrust, boardID: UUID) {
        guard let coordinator = canvasRegistry.coordinator(for: boardID) else {
            showRefusal("The board is not ready yet. Try pasting the link again.")
            return
        }
        do {
            expectPastedPage(item, url: url, trust: trust)
            try pastedLinkRouter.open(url, trust: trust, islandID: item.islandID, on: coordinator)
            Trace.line("paste: link opened url=\(url.absoluteString) trust=\(trust.rawValue)")
        } catch {
            Trace.line("paste: preview failed error=\(error)")
            showRefusal("Couldn't open the pasted link on this board.")
        }
    }

    func reconnectPx0Island(_ islandID: String, descriptor: PreviewDescriptor, boardID: UUID) async -> Bool {
        let boardCwd = manager.boards.first(where: { $0.id == boardID })?.cwd
        guard let url = await px0Servers.liveURL(islandID: islandID, descriptor: descriptor, boardID: boardID,
                                                 boardCwd: boardCwd) else { return false }
        guard let coordinator = canvasRegistry.coordinator(for: boardID) else {
            Trace.line("px0 island reconnect failed island=\(islandID) reason=board not open")
            return false
        }
        do {
            try coordinator.repointPreview(islandID, url: url)
        } catch {
            Trace.line("px0 island reconnect failed island=\(islandID) error=\(error)")
            return false
        }
        Trace.line("px0 island reconnect island=\(islandID) old=\(descriptor.url.absoluteString) new=\(url.absoluteString)")
        return true
    }

    // MARK: - Served previews by voice

    /// nil when Canvas serves nothing for the island; no unit (as after a relaunch) is `notStarted`.
    func servedState(boardID: UUID, islandID: String,
                     descriptor: PreviewDescriptor) -> Decide.BoardState.ServedIsland? {
        let px0 = Px0Server.isPx0Island(islandID, descriptor: descriptor)
        guard descriptor.recipe != nil || px0 else { return nil }
        let holder = ServeHolder(boardID: boardID, token: px0 ? "px0" : islandID)
        let state: Decide.BoardState.ServedIsland.State
        if let key = serveSupervisor.key(for: holder) {
            switch serveSupervisor.status(key) {
            case .starting, .running: state = .up
            case .crashed, .notReady, .stopped, .failed: state = .down
            }
        } else {
            state = .notStarted
        }
        let deck = deckFolder(descriptor)
        return .init(surface: islandID, title: descriptor.title, state: state, isDeck: deck != nil,
                     buttons: deck.map(deckButtons(folder:)) ?? [])
    }

    /// Runs as the island's buttons do: Stop stops the unit for every holder; consent first for an unapproved command.
    func controlServedIsland(boardID: UUID, control: Decide.ServeControl, islandID: String) -> Decide.ServeOutcome {
        guard let descriptor = canvasRegistry.coordinator(for: boardID)?.previewDescriptor(for: islandID) else {
            Trace.line("serve control island=\(islandID) not run reason=no preview")
            return .failed
        }
        switch control {
        case .start, .restart, .stop: break
        default: return controlDeck(boardID: boardID, control: control, islandID: islandID, descriptor: descriptor)
        }
        let px0 = Px0Server.isPx0Island(islandID, descriptor: descriptor)
        let holder = ServeHolder(boardID: boardID, token: px0 ? "px0" : islandID)
        let key = serveSupervisor.key(for: holder)
        let label = "Preview — \(descriptor.title.prefix(48))"
        Trace.line("serve control island=\(islandID) control=\(control.rawValue) px0=\(px0) "
                   + "key=\(key.map { "\($0)" } ?? "none")")
        if control == .stop {
            guard let key else { return .failed }
            serveSupervisor.stop(key)
            return .done
        }
        if let key {
            do {
                try serveSupervisor.restart(key)
            } catch {
                manager.notifications.post(sessionLabel: label, kind: .error, detail: "preview not started — \(error)",
                                           boardID: boardID)
                return .failed
            }
            // px0's holder is the board, not the island: a new port reaches the island only through a reconnect.
            if px0 { Task { _ = await reconnectPx0Island(islandID, descriptor: descriptor, boardID: boardID) } }
            return .done
        }
        if px0 {
            Task { _ = await reconnectPx0Island(islandID, descriptor: descriptor, boardID: boardID) }
            return .done
        }
        return startServedIsland(islandID: islandID, boardID: boardID, label: label)
    }

    @discardableResult
    func startServedIsland(islandID: String, boardID: UUID, label: String) -> Decide.ServeOutcome {
        servedAutoStart.noteStarted(islandID: islandID, boardID: boardID)
        switch previewHandoffs.start(islandID: islandID, boardID: boardID) {
        case .registered, .updated:
            return .done
        case let .rejected(message), let .unavailable(message):
            manager.notifications.post(sessionLabel: label, kind: .error, detail: message, boardID: boardID)
            return .failed
        case let .needsConsent(command, folder):
            _ = manager.notifications.ask(
                sessionLabel: label, detail: "Run `\(command)` in \(folder)?", actions: [.run, .notNow],
                boardID: boardID
            ) { [weak self] action in
                guard action == .run, let self else { return }
                switch self.previewHandoffs.startApproved(islandID: islandID, boardID: boardID) {
                case let .rejected(message), let .unavailable(message):
                    self.manager.notifications.post(sessionLabel: label, kind: .error, detail: message,
                                                    boardID: boardID)
                default:
                    break
                }
            }
            return .awaitingConsent
        case .ignored:
            return .failed
        }
    }

    func showPasteBanner(_ item: PastedItem, talkIsOn: Bool, boardID: UUID) {
        pasteBanner.show(item, talkIsOn: talkIsOn, boardID: boardID)
    }

    func sendUserTurn(_ text: String, context: String?) async {
        _ = await voice.sendUserTurn(text, context: context, source: .typed)
    }

    func clipboardImage() -> PastedImageBytes? { AppKitSurfaces.readClipboardImage() }

    func clipboardDocument() -> URL? { AppKitSurfaces.readClipboardDocument() }

    /// Writes an image turn made with Talk off to the conversation; no reply.
    func keepImageTurn(_ text: String, context: String, boardID: UUID) {
        guard let journal, let board = manager.boards.first(where: { $0.id == boardID }) else {
            Trace.line("paste held as context kind=image talk=off not written reason=no ledger or board")
            return
        }
        let scope = ConversationScope.board(id: boardID, sessionID: board.sessionID)
        do {
            try journal.recordTurn(scope, speaker: .user,
                                   text: UserContextAggregator.userMessage(text: text, context: context))
        } catch {
            Trace.line("paste held as context kind=image talk=off not written error=\(error)")
            return
        }
        voice.noteTranscriptChanged()
        Trace.line("paste held as context kind=image no reply talk=off board=\(String(boardID.uuidString.prefix(8)))")
    }
}

extension AppModel: GlobalKeyHost {
    typealias Session = AgentSession

    var conversationIsLive: Bool { voice.conversation.status == .live }
    var conversationIsTransitioning: Bool { [.starting, .stopping].contains(voice.conversation.status) }
    var isDictating: Bool { voice.isDictating }
    func beginDictation() { _ = voice.beginDictation() }
    func cancelDictation() { voice.cancelDictation() }
    func finishDictation() async -> String? { await voice.finishDictation() }

    func toggleConversation(session: AgentSession, repoPath: String) async {
        await voice.toggleConversation(session: session, repoPath: repoPath)
    }

    func stopConversation() async { await voice.stopConversation(reason: "call_key") }

    func contextState(for boardID: UUID) -> BoardContextState { manager.contextState(for: boardID) }
    func showRecording(boardName: String) { hud.showRecording(boardName: boardName) }
    func hideHUD() { hud.hide() }
    func showBriefPanel(targetName: String) { briefPanel.show(model: self, targetName: targetName) }
    func setTranscribingDictation(_ transcribing: Bool) { isTranscribingDictation = transcribing }
}

extension SpokenReplyCaption {
    /// A reply that is not the current one, or a conversation that is not live, counts as heard whole.
    @MainActor
    static func progress(of reply: String, conversation: ConversationPresentation,
                         playedSeconds: Double?) -> AuthoringCoordinator.SpokenProgress {
        let current = conversation.assistantResponse
        guard conversation.status == .live, !current.isEmpty, sameReply(current, reply) else { return .finished }
        guard conversation.state == .speaking else {
            return conversation.spokenAssistantResponse.isEmpty ? .notStarted : .finished
        }
        let heard = heardReply(current, spoken: conversation.spokenAssistantResponse, playedSeconds: playedSeconds,
                               charactersPerSecond: BicycleCloudSpeechSession.fallbackCharactersPerSecond)
        return .heard(heard.count)
    }

    /// The conversation's copy is the model's text; the island's is the spoken reply without cues.
    private static func sameReply(_ one: String, _ other: String) -> Bool {
        func key(_ text: String) -> String {
            String(text.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(24))
        }
        let a = key(one), b = key(other)
        return !a.isEmpty && (a.hasPrefix(b) || b.hasPrefix(a))
    }
}

// MARK: - Change map builder

extension AppModel {
    static let changeMapBuilder: any ChangeMapBuilding = ChangeMapBuilder()
}

private final class FirstOf<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    func set(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock(); self.continuation = continuation; lock.unlock()
    }

    func resume(_ value: Value) {
        lock.lock()
        let held = continuation
        continuation = nil
        lock.unlock()
        held?.resume(returning: value)
    }
}
