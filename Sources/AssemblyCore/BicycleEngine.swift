import Foundation
import Synchronization
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import PerceiveCore
import Compose
import Stage

/// Events in (`handle`), commands out (`commands`), driving the Mac's own chains and presenters. Not yet wired: the decider's answer to a whiteboard edit, retrieval and working memory.
@MainActor
public final class BicycleEngine {
    public nonisolated let commands: AsyncStream<CoreCommand>
    private nonisolated let continuation: AsyncStream<CoreCommand>.Continuation

    public let capabilities: CapabilitySet
    public private(set) var settings: CoreAssemblerSettings
    public private(set) var start: StartConfig?
    public let surfaces: RecordingBoardSurface
    public let ledger: MemoryConversationLedger
    public let boards: EngineBoards
    /// A seam for tests, which must not touch the shared registry.
    public var skillPackLoader: @MainActor ([String: Data]) -> Void = { PresentationSkillRegistry.shared.load(packs: $0) }
    private var personalSettings = CoreSettings()
    private var loadedPacks: [String]?
    public private(set) var voiceTurns: VoiceTurnPresenter!
    public private(set) var authoring: AuthoringCoordinator!
    /// Writes a pasted PR's overview island ahead.
    private(set) var followUps: FollowUpDriver?
    /// The one narrator of island Loop walks, as the Mac's `AppModel.loopNarrator`; holds `loopVoice` weakly.
    let loopNarrator: LoopNarrator
    private var loopVoice: EngineLoopVoice?
    public private(set) var islandActions: IslandActionRouter!
    public private(set) var boardEvents: BoardEventRouter!
    public private(set) var whiteboard: CollaborationPresenter!
    public let workingMemory = EngineWorkingMemory()
    /// So `finish` removes only its own.
    private var installedExampleWriter = false
    public let staging: BoardStagingFactory
    public let walkRegistry = WalkRegistry()
    /// The Mac-vs-engine parity test reads Decide's decisions here.
    public var presentationObserver: (@MainActor (PresentationRequest) -> Void)?

    public let pastes = EnginePastes()
    /// The pull requests the host read itself, which `WebChangeMapBuilder` answers from.
    public let suppliedPullRequests = EngineSuppliedPullRequests()
    /// A seam for tests.
    public var pasteTurnWait: Duration = DocumentText.pasteTurnWait

    private let router: (any VoiceTurnRouting)?
    private let player: CommandUtterancePlayer
    let voicePlayer: CommandUtterancePlayer
    let voiceState = EngineVoiceState()
    /// Read off the main actor by the ledger.
    let voiceOn = LiveFlag()
    private let walkPlayer: CommandUtterancePlayer
    private let agentPlayer: CommandUtterancePlayer
    /// An event's notice with the mic off, on the agent player.
    private(set) lazy var noticeSpeaker = QueueSpeaker(queue: SpeechQueue(player: agentPlayer))
    /// Offers to dive into a supplied pull request after the paste wait, as the Mac's `AppModel.pasteOpener`.
    private(set) lazy var pasteOpener = PastedPullRequestOpener(
        live: { [weak self] in self?.voiceState.session != nil },
        talking: { [weak self] in self?.voiceTurnInProgress ?? false },
        boardOnScreen: { [weak self] in self?.activeBoardID },
        wait: { JevThresholds.pasteOpeningWaitDefault },
        skillIsland: { PresentationSkillRegistry.shared.skillIsland(board: $0) },
        offer: { [weak self] pr, _ in self?.eventHost.eventSink.receive(.pastedPullRequest(pr)) })
    /// `nil` on a host without agents.
    private(set) var agentRuns: WebAgentRuns?
    private var runProgress: AgentProgress.Observer?
    private let whiteboardProcess = WhiteboardProcessIntent()
    private let mirror = WhiteboardMirror()
    private let speechState = EngineSpeechState()
    let eventHost = EngineEventHost()
    /// The whiteboard draws there.
    var currentBoardID: UUID? { didSet { refreshSpeechBoard() } }
    let speechBoard: SpeechBoard

    func refreshSpeechBoard() { speechBoard.set(voiceState.session?.boardID ?? currentBoardID) }
    /// For an in-process host (the Mac): the board a `caption` belongs to.
    public var activeBoardID: UUID? { currentBoardID }
    /// A change rebuilds the chain: the typed one before its next turn, the spoken one once listening.
    struct ChainRoute: Equatable {
        var credential: VoiceCredential
        var model: String
        var speaksTypedReplies: Bool
    }
    var currentRoute: ChainRoute {
        ChainRoute(credential: settings.credential, model: settings.model, speaksTypedReplies: settings.speakTypedReplies)
    }
    private var typedRoute: ChainRoute?
    private let typed = TypedTurns()
    let settingsBox: EngineSettingsBox
    /// The boards' repo knowledge bases in the shared retrieval index.
    let repoKnowledge: EngineRepoKnowledge
    private let sessions: EngineSessions
    private let outcomes = HeldVisuals()
    private let boardContext: BoardContextProvider

    init(capabilities: CapabilitySet, settings: CoreAssemblerSettings, router: (any VoiceTurnRouting)?,
         openUIPrompt: String) {
        let (commands, continuation) = AsyncStream<CoreCommand>.makeStream()
        self.commands = commands
        self.continuation = continuation
        self.capabilities = capabilities
        self.settings = settings
        self.router = router
        let speechBoard = SpeechBoard()
        self.speechBoard = speechBoard
        let emit: @Sendable (CoreCommand) -> Void = { continuation.yield($0.onBoard(speechBoard.value)) }
        player = CommandUtterancePlayer(owner: "reply", emit: emit)
        walkPlayer = CommandUtterancePlayer(owner: "walk", emit: emit)
        agentPlayer = CommandUtterancePlayer(owner: "agent", emit: emit)
        voicePlayer = CommandUtterancePlayer(owner: Self.voiceOwner, emit: emit)
        surfaces = RecordingBoardSurface(emit: { continuation.yield($0) })
        let speechState = speechState
        let voiceOn = voiceOn
        let recorded = RowRelay()
        ledger = MemoryConversationLedger(onRecord: { row in
            recorded.forward(row)
            guard row.speaker == .canvas else { return }
            // The row keeps its cue markers for the board; the reader sees the words only.
            continuation.yield(.caption(CueMarkers.strip(row.text)))
            continuation.yield(.turnState(voiceOn.value ? .listening : .off))
            Task { @MainActor in speechState.isTurnInProgress = false }
        })
        // The diff and its trace are shared with the Mac (`TurnLedger.GenerationWatch`); only the send is the web's.
        let generations = TurnLedger.GenerationWatch()
        TurnLedger.observe {
            for change in generations.refresh().changes {
                continuation.yield(.generationStatus(boardID: change.boardID, text: change.now?.phase.text))
            }
        }
        settingsBox = EngineSettingsBox(settings)
        let embedSettings = settingsBox
        repoKnowledge = EngineRepoKnowledge(
            settings: settingsBox,
            embedder: CloudBoardEmbedder(http: capabilities.http,
                                         base: { embedSettings.current.credential.baseURL ?? FastMode.baseURL }))
        sessions = EngineSessions(host: capabilities.sessions)
        let registry = surfaces.registry
        loopNarrator = LoopNarrator(registry: registry)
        let surfaces = surfaces
        boards = EngineBoards(storage: capabilities.boards ?? BlobBoardStorage(blobs: capabilities.blobs), ledger: ledger,
                              document: { id in surfaces.coordinator(for: id).map { Array($0.document.objects.values) } })
        let namingSettings = settingsBox
        boards.namer = EngineBoards.modelNamer(models: capabilities.models, route: {
            let settings = namingSettings.current
            return (settings.credential, settings.model)
        })
        if capabilities.flags.boardSync { boards.cloud = Self.cloudStore(capabilities.http, settings: settingsBox) }
        boardContext = BoardContextProvider(registry: registry)
        // The turn-start step's flush, as the Mac's `SessionWiring.installBoardContext` sets it.
        boardContext.flushNarration = { [registry] boardID in
            _ = await registry.coordinator(for: boardID)?.flushNarration(reason: .turnBoundary)
        }
        let walkSpeaker = QueueSpeaker(queue: SpeechQueue(player: walkPlayer))
        staging = StagingAssembly.factory(
            registry: registry, walkRegistry: walkRegistry, whiteboardProcess: whiteboardProcess,
            boardContextProvider: boardContext, sources: EngineSnapshotSources(), sessions: sessions,
            speaker: EngineWalkSpeaking(walkSpeaker))
        // Decide plans only what this host can do.
        staging.capabilities = capabilities.flags
        // A supplied PR's change map and size, as the Mac's.
        let pullRequests = WebChangeMapBuilder(supplied: suppliedPullRequests)
        staging.changeMaps = ChangeMapDesk(builder: pullRequests, registry: registry)
        staging.pullRequestSizes = pullRequests
        let workingIslands = WorkingIslandDriver(registry: registry, activity: nil, authoringEnabled: { true })
        let built = AuthoringAssembly.authoring(
            registry: registry, sessions: sessions, workingIslands: workingIslands, signals: nil,
            systemPrompt: AuthoringRunner.systemPrompt(openUIPrompt: openUIPrompt),
            routes: EngineAuthoringRoutes(settings: settingsBox), voice: NoSpokenTurns(),
            sendClickAsTypedTurn: { [weak self] text, context, islandID, blockID, boardID in
                await self?.typedTurn(text, boardID: boardID, context: context, originIslandID: islandID,
                                      originBlockID: blockID, source: .click) ?? false
            },
            http: capabilities.http)
        authoring = built.authoring
        followUps = built.followUps
        let mirror = mirror
        let makeDrawer: CollaborationPresenter.MakeDrawer = { registry, boardID, layout in
            RecordingCanvasDrawer(inner: CollaborationPresenter.plainDrawer(registry, boardID, layout),
                                  registry: registry, boardID: boardID, mirror: mirror, emit: emit)
        }
        let adopter = WalkScriptAdopter(registry: registry, whiteboardProcess: whiteboardProcess, staging: staging,
                                        makeDrawer: { boardID in makeDrawer(registry, boardID, nil) })
        let settingsBox = settingsBox
        let collaboration = CollaborationHTTPModel(client: capabilities.http, route: {
            let settings = settingsBox.current
            return CollaborationHTTPModel.Route(credential: settings.credential, model: settings.model)
        })
        let provider = boardContext
        let whiteboardProcess = whiteboardProcess
        whiteboard = CollaborationPresenter(
            registry: registry,
            boardID: { [weak self] in self?.currentBoardID },
            journalEvents: { _ in [] },
            model: collaboration,
            context: { id in provider.record(for: id) },
            // Nothing drawn is said, not left silent.
            speak: { line in
                Task { _ = await walkSpeaker.say(Utterance(line), as: .announcement(.waitForPause)) }
            },
            // Filed under the turn's operation: `adoptWalkScript` reads it by the script's operation, and nil left every walk waiting at step 1.
            process: { request in
                whiteboardProcess.process(question: request.question, operation: request.operationID)
            },
            onScript: { boardID, script, startOver in
                await adopter.adoptWalkScript(script, boardID: boardID, startOver: startOver)
            },
            owns: { boardID, operation in whiteboardProcess.owns(operation, boardID: boardID) },
            exampleWriter: ExampleWriterModel(model: collaboration, name: {
                "authoring/" + settingsBox.current.model
            }, effort: { "default" }),
            makeDrawer: makeDrawer)
        // Without a writer a teaching turn takes another path. The task list is process-wide: a host that already installed one keeps its own.
        if ExampleFormMode.current == .primitives, !ExampleWriterTasks.shared.hasWriter {
            let presenter = whiteboard!
            ExampleWriterTasks.shared.setWriter { request in await presenter.writeExample(request) }
            installedExampleWriter = true
        }
        voiceTurns = VoiceTurnPresenter(
            sessions: sessions, followUps: built.followUps, authoring: built.authoring, outcomes: outcomes,
            boardContext: boardContext, registry: registry,
            whiteboard: whiteboard)
        islandActions = IslandActionRouter(
            sessions: sessions, consents: NoConsents(), evidence: EvidenceOpener(registry: registry),
            narrator: loopNarrator,
            guesses: IslandGuessRecorder(registry: registry, signals: nil), followUps: built.followUps)
        boardEvents = BoardEventRouter(walkRegistry: walkRegistry, narrator: loopNarrator,
                                       voice: speechState, registry: registry, events: eventHost)
        installAgentRuns()
        installEventRunner()
        let loopVoice = EngineLoopVoice(engine: self)
        self.loopVoice = loopVoice
        loopNarrator.voice = loopVoice
        installWalks()
        installSourceTurns()
        recorded.set { [weak self] row in
            Task { @MainActor in self?.recorded(row) }
        }
        surfaces.onChanged = { [weak self] boardID in self?.boards.changed(boardID) }
        // A board's turns stay in memory while it is the page's or the mic's.
        boards.inUse = { [weak self] boardID in
            guard let self else { return false }
            return self.currentBoardID == boardID || self.voiceState.session?.boardID == boardID
        }
        boards.onRenamed = { [weak self] in
            guard let self else { return }
            self.emitCommand(await self.boards.listCommand())
        }
        // A save the cloud refused as stale reopens the board from the cloud's copy.
        boards.onSyncState = { [weak self] boardID, state, holder in
            self?.emitCommand(.boardSync(boardID: boardID, state: state, holder: holder))
        }
        boards.onCloudNewer = { [weak self] boardID in
            guard let self else { return }
            if self.currentBoardID == boardID {
                await self.reopenFromCloud(boardID)
            } else {
                if self.surfaces.coordinator(for: boardID) != nil, self.voiceState.session?.boardID != boardID {
                    self.surfaces.unregister(boardID)
                }
                self.boards.forget(boardID)
            }
        }
    }

    // MARK: - Web agents (docs/web/agent37-agents.md)

    /// An answer becomes an island; its line, or a failure's reason, is said when the conversation is idle.
    private func installAgentRuns() {
        if let host = capabilities.runHost {
            followRuns(host)
            return
        }
        guard let runner = capabilities.agents else { return }
        if let web = runner as? WebAgentRunner {
            let settingsBox = settingsBox
            web.setBase { settingsBox.current.credential.baseURL ?? FastMode.baseURL }
        }
        let runs = WebAgentRuns(runner: runner)
        let voiceTurns = voiceTurns!
        runs.present = { [weak self] boardID, brief, answer in
            var request = PresentationRequest(place: .island, question: brief, spokenGist: answer.spoken,
                                              spokenReply: answer.spoken, voiceContext: answer.detail)
            request.passages = [AuthorPassage(source: "agent", title: brief, text: answer.detail)]
            self?.presentationObserver?(request)
            voiceTurns.presentIsland(sessionID: Self.sessionID(for: boardID), request: request, turns: [])
        }
        let speaker = QueueSpeaker(queue: SpeechQueue(player: agentPlayer))
        runs.speak = { line in
            Task { _ = await speaker.say(Utterance(line), as: .announcement(.waitForPause)) }
        }
        runs.record = { [weak self] boardID, line in
            guard let self else { return }
            let scope = ConversationScope.board(id: boardID, sessionID: Self.sessionID(for: boardID))
            do { try self.ledger.recordTurn(scope, speaker: .agent, text: line) }
            catch { Trace.line("agents: answer not recorded: \(error)") }
        }
        runs.conversation = { [weak self] in
            guard let self, self.voiceState.session != nil else { return (.off, false) }
            return (self.voiceState.lastState ?? .listening, true)
        }
        runs.progress = { [weak self] in self?.emitCommand($0) }
        agentRuns = runs
    }

    /// The host's boards present, announce and keep their runs; the engine only reports progress.
    private func followRuns(_ host: any BoardRunHost) {
        let observer = AgentProgress.Observer { [weak self] in self?.emitCommand($0) }
        host.runEvents.addObserver(observer)
        runProgress = observer
    }

    func agentDispatch(boardID: UUID?, lane: TurnLane, history: any ConversationHistoryReading) -> (any FrameProcessor)? {
        if let host = capabilities.runHost {
            return boardID.flatMap { host.dispatchStage(boardID: $0, lane: lane, history: history) }
        }
        return agentRuns.map { WebDispatchSink(runs: $0, boardID: boardID) }
    }

    /// The host's policy where boards own runs; else `.agentDecides`, a brief sent without asking.
    func agentConfirmation() -> ConfirmationGate? {
        guard agentRuns != nil || capabilities.runHost != nil else { return nil }
        let settingsBox = settingsBox
        let classify = CoreTurnRouter.modelClassifier(models: capabilities.models, route: {
            let settings = settingsBox.current
            return (settings.credential, settings.model)
        })
        return ConfirmationGate(classifier: ModelConfirmationClassifier(classify: classify), policy: capabilities.runHost?.confirmationPolicy ?? .agentDecides)
    }

    // MARK: - Boards, history and settings

    static func cloudStore(_ http: any HTTPClient, settings: EngineSettingsBox) -> CloudBoardStore {
        CloudBoardStore(http: http, base: { settings.current.credential.baseURL ?? FastMode.baseURL })
    }

    private func recorded(_ row: MemoryConversationLedger.Row) {
        guard let boardID = row.scope.boardID else { return }
        boards.changed(boardID)
        if row.speaker == .canvas { boards.considerNaming(boardID) }
    }

    private func settingsApplied() {
        settingsBox.current = settings
        repoKnowledge.sync(settings)
        applySkillPacks()
        emitCommand(.settings(settings.effective(merging: personalSettings)))
        Task { @MainActor [weak self] in await self?.voiceRouteChanged() }
    }

    /// Only packs whose files came in `start` can be loaded.
    private func applySkillPacks() {
        guard let wanted = settings.skillPacks, wanted != loadedPacks, let start else { return }
        var config = start
        config.skillPacks = wanted
        let files = config.skillPackFiles
        Trace.line("[core] skill packs on=\(wanted.joined(separator: ",")) files=\(files.count)")
        skillPackLoader(files)
        loadedPacks = wanted
    }

    /// An open board is sent whole again; an id never stored opens empty.
    private func openStoredBoard(_ boardID: UUID) async {
        await leaveBoard(for: boardID)
        // Claim first, so a newer cloud copy is what opens.
        if case .editing(cloudNewer: true) = await boards.claim(boardID), surfaces.coordinator(for: boardID) != nil {
            closeForReload(boardID)
        }
        if surfaces.coordinator(for: boardID) != nil {
            await boards.ensureRows(boardID)
            surfaces.replay(boardID)
        } else {
            await ensureBoard(boardID, fromCloud: true)
        }
        currentBoardID = boardID
        let history = BlobBoardStorage.history(ledger.rows(boardID: boardID))
        Trace.line("boards: opened \(boardID.uuidString.prefix(8)) turns=\(history.count)")
        emitCommand(.boardOpened(boardID: boardID, title: boards.title(boardID), history: history))
        if let held = boards.state(boardID) {
            emitCommand(.boardSync(boardID: boardID, state: held.state, holder: held.holder))
        }
    }

    /// The account's own board for the link, else the shared board as a read-only preview.
    private func openPublicBoard(_ slug: String) async {
        if let own = await boards.ownBoard(forSlug: slug) {
            await openStoredBoard(own)
            return
        }
        let shared: CloudBoardStore.PublicBoard?
        do {
            guard let cloud = boards.cloud else { throw CloudBoardStore.Failure(what: "open", status: 0, body: "board sync is off") }
            shared = try await cloud.publicBoard(slug)
        } catch {
            emitCommand(.notice("Couldn't open this board: \(error.localizedDescription)"))
            return
        }
        guard let shared else {
            emitCommand(.notice("This board isn't shared"))
            return
        }
        let boardID = shared.snapshot.boardID
        await leaveBoard(for: boardID)
        closeForReload(boardID)
        let loaded = boards.preview(shared, slug: slug)
        openBoard(boardID, events: loaded.snapshot.journal(sessionID: Self.sessionID(for: boardID)))
        currentBoardID = boardID
        Trace.line("boards: previewing \(slug) turns=\(loaded.rows.count)")
        emitCommand(.boardOpened(boardID: boardID, title: loaded.snapshot.title,
                                 history: BlobBoardStorage.history(loaded.rows), preview: slug, sharedBy: shared.sharedBy))
    }

    /// The board a turn may change: a preview is first copied into the account and opened. `nil`: the copy failed.
    func ownedBoard(_ boardID: UUID) async -> UUID? {
        guard boards.previewSlug(boardID) != nil else { return boardID }
        do {
            let copy = try await boards.copyPreview(boardID)
            closeForReload(boardID)
            await openStoredBoard(copy)
            return copy
        } catch let failure as CloudBoardStore.Failure where failure.isQuota {
            emitCommand(.notice("You have too many boards. Delete one to copy this board."))
        } catch let failure as CloudBoardStore.Failure where failure.isNotFound {
            emitCommand(.notice("This board is no longer shared"))
        } catch {
            emitCommand(.notice("Couldn't copy this board: \(error.localizedDescription)"))
        }
        return nil
    }

    private func setBoardPublic(_ boardID: UUID, _ isPublic: Bool) async {
        do {
            try await boards.setPublic(boardID, isPublic)
        } catch {
            emitCommand(.notice("Couldn't change sharing: \(error.localizedDescription)"))
        }
        emitCommand(await boards.listCommand())
    }

    private func closeForReload(_ boardID: UUID) {
        if let open = surfaces.coordinator(for: boardID) {
            // The page drops the old copy's islands; the reopen replays the new copy's.
            for object in open.document.objects.values.sorted(by: { $0.id < $1.id }) where object.kind == .island {
                emitCommand(.board(.removeIsland(boardID: boardID, islandID: object.id)))
            }
            surfaces.unregister(boardID)
        }
        boards.forget(boardID)
    }

    func reopenFromCloud(_ boardID: UUID) async {
        if voiceState.session?.boardID == boardID { await closeVoice() }
        closeForReload(boardID)
        await openStoredBoard(boardID)
    }

    private func takeOver(_ boardID: UUID) async {
        switch await boards.claim(boardID, takeOver: true) {
        case .editing:
            await reopenFromCloud(boardID)
        case .heldElsewhere, .unclaimed:
            Trace.line("boards: take over of \(boardID.uuidString.prefix(8)) did not go through")
            if let held = boards.state(boardID) {
                emitCommand(.boardSync(boardID: boardID, state: held.state, holder: held.holder))
            }
        }
    }

    /// `true` when the turn may go ahead; otherwise the page shows the holder with Take over.
    func mayChange(_ boardID: UUID) -> Bool {
        guard boards.isReadOnly(boardID) else { return true }
        let holder = boards.state(boardID)?.holder
        Trace.line("boards: turn on \(boardID.uuidString.prefix(8)) refused: open on \(holder ?? "another device")")
        emitCommand(.boardSync(boardID: boardID, state: .heldElsewhere, holder: holder))
        return false
    }

    /// The cloud is asked only by `openBoard`, so a turn never waits on it.
    @discardableResult
    func ensureBoard(_ boardID: UUID, fromCloud: Bool = false) async -> String {
        let sessionID = Self.sessionID(for: boardID)
        guard surfaces.coordinator(for: boardID) == nil else {
            // Its turns may have been let go: read them back.
            await boards.ensureRows(boardID)
            return sessionID
        }
        guard let loaded = await boards.load(boardID, fromCloud: fromCloud) else { return openBoard(boardID) }
        boards.hydrate(boardID, rows: loaded.rows)
        // Another event may have opened it while storage answered.
        guard surfaces.coordinator(for: boardID) == nil else { return sessionID }
        return openBoard(boardID, events: loaded.snapshot.journal(sessionID: sessionID))
    }

    /// The board left stops its walk, as a new turn stops it.
    private func leaveBoard(for boardID: UUID) async {
        guard let left = currentBoardID, left != boardID else { return }
        if let player = staging.existingWalkPlayer(for: left) { await player.stop() }
        await walkPlayer.cancelCurrent()
        // A later save of it takes the claim again, for 90 s.
        if voiceState.session?.boardID != left { await boards.release(left) }
    }

    private func newBoard() async {
        let boardID = UUID()
        await leaveBoard(for: boardID)
        boards.hydrate(boardID, rows: [])
        openBoard(boardID)
        currentBoardID = boardID
        emitCommand(.boardOpened(boardID: boardID, title: "", history: []))
        _ = await boards.claim(boardID)
    }

    private func deleteBoard(_ boardID: UUID) async {
        if voiceState.session?.boardID == boardID { await closeVoice() }
        if surfaces.coordinator(for: boardID) != nil { surfaces.unregister(boardID) }
        ledger.remove(boardID: boardID)
        if currentBoardID == boardID { currentBoardID = nil }
        await boards.delete(boardID)
    }

    public func handle(_ event: CoreEvent) async {
        switch event {
        case let .start(config):
            let first = start == nil
            start = config
            if first {
                await openWorkingMemory()
                loadedPacks = config.skillPacks
                if settings.skillPacks == nil { settings.skillPacks = config.skillPacks }
            }
            if boards.cloud == nil, config.capabilities.boardSync {
                boards.cloud = Self.cloudStore(capabilities.http, settings: settingsBox)
            }
            boards.cloud?.device = config.device
            personalSettings.values.merge(config.settings.values) { _, new in new }
            settings.apply(config.settings)
            settingsApplied()
        case let .settingsChanged(values):
            personalSettings.values.merge(values.values) { _, new in new }
            settings.apply(values)
            settingsApplied()
        case .listBoards:
            emitCommand(await boards.listCommand())
        case let .openBoard(boardID):
            await openStoredBoard(boardID)
        case .newBoard:
            await newBoard()
        case let .renameBoard(boardID, title):
            await boards.rename(boardID, title: title)
            emitCommand(await boards.listCommand())
        case let .deleteBoard(boardID):
            await deleteBoard(boardID)
            emitCommand(await boards.listCommand())
        case let .takeOverBoard(boardID):
            await takeOver(boardID)
        case let .holdBoard(boardID, holder):
            boards.hold(boardID, holder: holder)
        case let .openPublicBoard(slug):
            await openPublicBoard(slug)
        case let .setBoardPublic(boardID, isPublic):
            await setBoardPublic(boardID, isPublic)
        case let .userText(text, boardID):
            await userText(text, boardID: boardID)
        case let .paste(boardID, kind, text):
            await paste(boardID: boardID, kind: kind, text: text)
        case let .pullRequest(boardID, pr):
            await pullRequest(boardID: boardID, pr: pr)
        case let .speechStarted(id):
            await speechPlayer(for: id).started(id)
        case let .speechEnded(id, heard):
            let player = speechPlayer(for: id)
            if player === voicePlayer, heard.wasCut {
                Trace.line("voice: \(id) cut, heard \(heard.text.count) chars"
                           + (heard.playedSeconds.map { String(format: " (%.2f s)", $0) } ?? ""))
            }
            await player.ended(id, heard: heard)
        case let .islandAction(islandID, action, boardID):
            if let boardID { await ensureBoard(boardID) }
            islandAction(islandID: islandID, action: action, boardID: boardID)
        case let .boardEvent(event):
            await boardEvent(event)
        case .hostReply, .hostChunk, .hostEnd:
            // The host's loop answers its own calls; nothing here waits.
            Trace.line("engine: \(event.type) reached the engine; the host loop routes these")
        case let .transcript(partial, final, turnEnd, transcriptEvent, turnIndex):
            await voiceTranscript(partial: partial, final: final, turnEnd: turnEnd, event: transcriptEvent,
                                  turnIndex: turnIndex)
        case .transcriptConnected:
            await voiceState.session?.transcriber.connectionOpened()
        case let .voiceActivity(speaking, level):
            await voiceActivity(speaking: speaking, level: level)
        case let .voiceToggle(on, boardID):
            await voiceToggle(on: on, boardID: boardID)
        case let .unknown(type):
            Trace.line("engine: unknown event \(type)")
        }
    }

    public func finish(waitingForReplyUpTo wait: TimeInterval = 5) async {
        await closeVoice(silently: true)
        await typed.end(waitingForReplyUpTo: wait)
        await boards.flush()
        if installedExampleWriter {
            ExampleWriterTasks.shared.setWriter(nil)
            installedExampleWriter = false
        }
        continuation.finish()
    }

    /// A store that cannot be read leaves memory off.
    private func openWorkingMemory() async {
        do {
            let store = try await BlobWorkingMemoryStore.open(blobs: capabilities.blobs, sessionFacts: FactStore())
            workingMemory.store = store
            authoring.workingMemory = WorkingMemoryCacheWriter(store: store)
            AuthoringAssembly.installKnowledgeSummary(on: authoring, memoryStore: store)
        } catch {
            Trace.line("working memory: off reason=\(error)")
        }
    }

    func emitCommand(_ command: CoreCommand) {
        continuation.yield(command)
    }

    private func speechPlayer(for id: String) -> CommandUtterancePlayer {
        if id.hasPrefix(walkPlayer.owner + "-") { return walkPlayer }
        if id.hasPrefix(agentPlayer.owner + "-") { return agentPlayer }
        if id.hasPrefix(voicePlayer.owner + "-") { return voicePlayer }
        return player
    }

    /// One per board, as the Mac pins it.
    public nonisolated static func sessionID(for boardID: UUID) -> String {
        boardID.uuidString.lowercased()
    }

    // MARK: - The board's islands and gestures

    /// With `boardID`, only that board's island takes it: islands on two boards can share an id.
    private func islandAction(islandID: String, action json: JSONValue, boardID: UUID?) {
        guard let holder = surfaces.board(holding: islandID, on: boardID) else {
            Trace.line("engine: islandAction on \(islandID)"
                       + (boardID.map { " (board \($0.uuidString.prefix(8)))" } ?? "")
                       + ", which no open board holds; dropped")
            return
        }
        if !surfaces.pageMessage(islandID: islandID, json, boardID: holder) {
            Trace.line("engine: islandAction on \(islandID) is not a page message; dropped")
        }
    }

    private func pressed(boardID: UUID, islandID: String, action: IslandAction) {
        Trace.line("engine: islandAction board=\(boardID.uuidString.prefix(8)) island=\(islandID) "
                   + "type=\(action.actionType) message=\(action.message.prefix(60))")
        currentBoardID = boardID
        islandActions.islandAction(boardID: boardID, islandID: islandID, action: action)
    }

    /// `markup` is the sketch page's change batch, lifted as the Mac's page change is.
    private func boardEvent(_ event: BoardEventDTO) async {
        guard boards.previewSlug(event.boardID) == nil else {
            Trace.line("engine: boardEvent \(event.kind.rawValue) on a shared preview; dropped")
            return
        }
        guard surfaces.coordinator(for: event.boardID) != nil else {
            Trace.line("engine: boardEvent \(event.kind.rawValue) on a board that is not open; dropped")
            return
        }
        if event.kind == .markup {
            await markup(event)
            return
        }
        if !surfaces.apply(event) {
            Trace.line("engine: boardEvent \(event.kind.rawValue) islands=\(event.islandIDs) not applied")
        }
    }

    private func markup(_ event: BoardEventDTO) async {
        guard let coordinator = surfaces.coordinator(for: event.boardID) else { return }
        var raw = event.markup ?? .array([])
        if case let .object(fields) = raw, let elements = fields["elements"] { raw = elements }
        do {
            let data = try CoreProtocol.makeEncoder().encode(raw)
            let elements = try CoreProtocol.makeDecoder().decode([IslandElement].self, from: data)
            Trace.line("engine: markup board=\(event.boardID.uuidString.prefix(8)) elements=\(elements.count)")
            await coordinator.handleIslandChange(elements: elements, appStateVersion: nil,
                                                 elementsJSON: String(decoding: data, as: UTF8.self))
        } catch {
            Trace.line("engine: markup does not decode as sketch elements: \(error)")
        }
    }

    // MARK: - Typed turns

    private func userText(_ text: String, boardID: UUID) async {
        // A link still being read holds the turn.
        await waitForPasteReads(boardID: boardID)
        _ = await typedTurn(text, boardID: boardID, source: .typed)
    }

    /// `false` when the turn could not be put.
    @discardableResult
    public func typedTurn(_ text: String, boardID: UUID, context: String? = nil, originIslandID: String? = nil,
                          originBlockID: String? = nil, source: Decide.TurnSource) async -> Bool {
        guard let boardID = await ownedBoard(boardID), mayChange(boardID) else { return false }
        await ensureBoard(boardID)
        let sessionID = openBoard(boardID)
        let scope = ConversationScope.board(id: boardID, sessionID: sessionID)
        currentBoardID = boardID
        // A turn began: the last turn's staging is dropped and the board's walk stops.
        whiteboardProcess.turnStarted()
        if let player = staging.existingWalkPlayer(for: boardID) { await player.stop() }
        speechState.isTurnInProgress = true
        continuation.yield(.turnState(.thinking))
        // A route change since the chain was built rebuilds it; the conversation resumes from the ledger.
        if let built = typedRoute, built != currentRoute {
            Trace.line("engine: settings changed (model=\(settings.model) speak=\(settings.speakTypedReplies));"
                       + " rebuilding the text chain")
            typedRoute = nil
            await typed.end(waitingForReplyUpTo: 5)
        }
        do {
            _ = try await typed.send(text, scope: scope, live: nil, context: context, originIslandID: originIslandID,
                                     originBlockID: originBlockID, source: source, build: { [weak self] scope, gate in
                guard let self else { throw CancellationError() }
                return await self.textSession(scope: scope, gate: gate)
            })
            return true
        } catch {
            Trace.line("engine: typed turn not answered: \(error)")
            continuation.yield(.turnState(.off))
            return false
        }
    }

    @discardableResult
    public func openBoard(_ boardID: UUID, events: [JournalEvent] = []) -> String {
        let sessionID = Self.sessionID(for: boardID)
        sessions.open(boardID)
        let wasOpen = surfaces.coordinator(for: boardID) != nil
        surfaces.open(boardID, sessionID: sessionID, events: events)
        if !wasOpen {
            surfaces.registry.addObserver(boardEvents, board: boardID)
            surfaces.coordinator(for: boardID)?.onIslandAction = { [weak self] islandID, action in
                self?.pressed(boardID: boardID, islandID: islandID, action: action)
            }
        }
        return sessionID
    }

    /// Less what this host lacks: confirmation gate, dispatch, draw sink, turn-start step and retrieval.
    private func textSession(scope: ConversationScope, gate: TypedTurns.LedgerGate) async -> TypedTurns.TextSession {
        typedRoute = currentRoute
        let gated = gate(ledger)
        let history = ConversationResume.read(ledger: gated, scope: scope).history(ledger: gated, scope: scope)
        let queue = VoiceChain.speakerQueue(textOnly: !settings.speakTypedReplies, shared: nil, player: player)
        let chain = await TurnChainBuilder.build(
            typed: true, history: history, scope: scope, ledger: gated,
            voiceTurn: voiceTurnSpec(history: history, boardID: scope.boardID, scope: scope),
            speech: withCues(TurnChainBuilder.Speech(queue: queue), boardID: scope.boardID),
            confirmation: agentConfirmation(),
            host: TurnChainBuilder.HostStages(turnStart: turnStartStage(boardID: scope.boardID),
                                              dispatch: agentDispatch(boardID: scope.boardID, lane: .typed, history: history)))
        return TypedTurns.TextSession(pipeline: await Pipeline(processors: chain.processors), history: history)
    }

    /// Without this the web drops every cue.
    func withCues(_ speech: TurnChainBuilder.Speech, boardID: UUID?) -> TurnChainBuilder.Speech {
        var speech = speech
        speech.fireCue = RegistryCueFiring.make(registry: surfaces.registry, boardID: boardID)
        speech.resetCues = RegistryCueFiring.makeReset(registry: surfaces.registry, boardID: boardID)
        return speech
    }

    func voiceTurnSpec(history: ConversationHistoryStore, boardID: UUID?,
                       scope: ConversationScope) -> TurnChainBuilder.VoiceTurn {
        let sender = capabilities.voice
            ?? ModelCallingVoiceStreaming(models: capabilities.models, wireFormat: settings.credential.wireFormat)
        let provider = boardContext
        let settingsBox = settingsBox
        let context = turnContext(boardID: boardID)
        var spec = TurnChainBuilder.VoiceTurn(
            sender: sender, credential: settings.credential, model: settings.model, context: context,
            router: turnRouter(boardID: boardID),
            boardState: staging.boardStateProvider(for: boardID),
            staging: staging.planStaging(for: boardID),
            presenter: presenter(history: history, boardID: boardID))
        if let boardID {
            spec.cueTable = { anchor, whiteboardTurn in
                provider.cueTable(for: boardID, anchor: anchor, whiteboardTurn: whiteboardTurn)
            }
        }
        spec.unsureBand = { settingsBox.current.unsureBand }
        // A change map walk's notes on the voice route, as the Mac's `LiveChangeMapNarrator`.
        if let planStaging = spec.staging as? AppPlanStaging {
            let narrator = Self.changeMapNarrator(models: capabilities.models, route: {
                let settings = settingsBox.current
                return (settings.credential, settings.model)
            })
            Task { await planStaging.useChangeMapNarrator(narrator) }
        }
        // Cut as this host's `SpeechChunkerProcessor()` cuts: adaptive, 80-character first chunk.
        spec.speechChunker = SpeechChunker.config(settings: VoiceTuningSettings(firstChunkCharacters: 80))
        spec.holdsUnspokenTail = ![.token, .word].contains(spec.speechChunker.granularity)
        // The board's repo knowledge base, searched each turn by the shared
        // retriever, as the Mac's `VoicePipelineFactory` sets it.
        spec.retriever = repoKnowledge.retriever(boardID: boardID, settings: settings)
        return spec
    }

    /// Flushes the board's narration and records the conversation before the voice model reads context.
    func turnStartStage(boardID: UUID?) -> (any FrameProcessor)? {
        guard let boardID else { return nil }
        let provider = boardContext
        return TurnStartProcessor { request in
            await provider.turnStarted(boardID: boardID, messages: request.messages,
                                       utterance: request.userUtterance, operationID: request.operationID)
        }
    }

    /// The voice turn's context on `boardID`, read off the main actor, as the Mac's `readTurnContext`.
    func turnContext(boardID: UUID?) -> @Sendable () -> VoiceContext.Assembled {
        let provider = boardContext
        let settingsBox = settingsBox
        let flags = capabilities.flags
        let memory = workingMemory
        let pastes = self.pastes
        let registry = surfaces.registry
        let inFlight = agentRuns?.inFlight
        let host = capabilities.runHost
        return {
            CoreAssembler.voiceContext(board: boardID.map { provider.record(for: $0) }, boardID: boardID,
                                       memory: boardID.flatMap { memory.load($0) },
                                       teachingDepth: settingsBox.current.teachingDepthLine,
                                       capabilities: flags,
                                       pastedItems: boardID.map { pastes.items(board: $0) } ?? [],
                                       sketchSelection: boardID.map { registry.sketchSelection(for: $0) } ?? [],
                                       inFlight: boardID.flatMap { host?.inFlightSummary(boardID: $0) ?? inFlight?.summary(board: $0) },
                                       repo: settingsBox.current.repo(for: boardID),
                                       repoIndexed: settingsBox.current.repo(for: boardID)
                                           .map { settingsBox.current.repoKnowledge[$0.lowercased()] != nil } ?? false)
        }
    }

    /// An island or drawing goes straight to its presenter with the conversation as it stands.
    func presenter(history: ConversationHistoryStore,
                   boardID: UUID?) -> @Sendable (PresentationRequest) async -> Void {
        let voiceTurns = self.voiceTurns!
        let sessionID = boardID.map(Self.sessionID(for:)) ?? ""
        return { request in
            Trace.line("presentation place=\(request.place.rawValue) placement=\(request.placement?.traceName ?? "none") "
                       + "question=\(request.question.prefix(60))")
            let turns = await history.messages
            await MainActor.run { [weak self] in
                self?.presentationObserver?(request)
                switch request.place {
                case .island:
                    voiceTurns.presentIsland(sessionID: sessionID, request: request, turns: turns)
                case .whiteboardNamed, .whiteboardCollaborate:
                    voiceTurns.presentWhiteboard(sessionID: sessionID, request: request, turns: turns)
                }
            }
        }
    }

    func turnRouter(boardID: UUID?) -> any VoiceTurnRouting {
        router ?? defaultRouter(boardID: boardID)
    }

    /// No System One route; the fallback reads the voice credential and model at each call.
    private func defaultRouter(boardID: UUID?) -> CoreTurnRouter {
        let settingsBox = settingsBox
        let provider = boardContext
        let route: @Sendable () -> (credential: VoiceCredential, model: String) = {
            let settings = settingsBox.current
            return (settings.credential, settings.model)
        }
        var readBoard: (@Sendable () -> BoardContext?)?
        var reportFiles: (@Sendable ([VoiceTurnRoutingInput.FileInPlay]) -> Void)?
        if let boardID {
            readBoard = { provider.record(for: boardID) }
            reportFiles = { files in
                provider.setFilesInPlay(ids: files.map { (id: $0.id, path: $0.path, title: $0.title) }, for: boardID)
            }
        }
        return CoreTurnRouter(jev: capabilities.jev ?? NoJev(),
                              classify: CoreTurnRouter.modelClassifier(models: capabilities.models, route: route),
                              boardContext: readBoard, onFilesInPlay: reportFiles)
    }
}

/// Set once at `start`, read by every turn's voice context.
public final class EngineWorkingMemory: Sendable {
    private let held = Mutex<BlobWorkingMemoryStore?>(nil)
    var store: BlobWorkingMemoryStore? {
        get { held.withLock { $0 } }
        set { held.withLock { $0 = newValue } }
    }
    public func load(_ boardID: UUID) -> WorkingMemory? { try? store?.load(boardID: boardID) }
}
