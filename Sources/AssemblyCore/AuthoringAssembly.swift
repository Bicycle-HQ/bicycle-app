import Base
import RuntimeCore
import KnowledgeBase
import VoiceTurn
import Compose
import Stage
import Foundation

/// Stateless, so the closures hold it strongly.
@MainActor
public protocol AuthoringAppRoutes: Sendable {
    nonisolated func credential() -> VoiceCredential?
    /// Bicycle's fast model on that route, else the setting.
    nonisolated func model() -> String
    nonisolated var authoringEnabled: Bool { get }
    func authorize() -> ModelCall.Authorize?
    func fallback(for board: Board?) async -> ModelFallbackRoute?
    func repairRoute(for board: Board?) async -> AuthoringCoordinator.RepairRoute
    nonisolated func renderVideo(_ brief: VideoBrief) async -> Result<VideoAsset, VideoRenderFailure>
    nonisolated func askJev(_ request: JevMediaRequest) async -> JevMediaAnswers?
}

@MainActor
public protocol ClickTurns: AnyObject {
    func sendUserTurn(_ text: String, context: String?, originIslandID: String?, originBlockID: String?,
                      source: Decide.TurnSource, pressed: AskPress?) async -> Bool
}

/// `false` when that lane cannot take it; the click is then authored directly.
public typealias ClickAsTypedTurn = @MainActor (_ text: String, _ context: String?, _ originIslandID: String,
                                                _ originBlockID: String?, _ boardID: UUID) async -> Bool

/// Settings are read on every job: the Settings window writes `voice-tuning.json` on each keystroke.
@MainActor
public enum AuthoringAssembly {

    public static func authoring(
        registry: CanvasCoordinatorRegistry, sessions: any SessionHosting, workingIslands: WorkingIslandDriver,
        signals: SignalLedger?, systemPrompt: String, routes: some AuthoringAppRoutes, voice: any ClickTurns,
        sendClickAsTypedTurn: @escaping ClickAsTypedTurn, http: any HTTPClient
    ) -> (authoring: AuthoringCoordinator, followUps: FollowUpDriver) {
        let signalLedger = signals
        // The checkout makes a signal findable again from a different board.
        let repoPath: (UUID) -> String? = { boardID in
            sessions.boards.first { $0.id == boardID }?.cwd
        }
        let authoring = AuthoringCoordinator(
            registry: registry,
            credential: { routes.credential() },
            systemPrompt: systemPrompt,
            model: { routes.model() },
            enabled: { routes.authoringEnabled },
            authorize: { routes.authorize() },
            // A failed read is no questions: an explanation is worth writing without them.
            anticipate: { boardID, subject in
                guard let signalLedger, let path = repoPath(boardID) else { return [] }
                return (try? signalLedger.priorQuestions(repoPath: path, subject: subject)) ?? []
            },
            // The same look-up path a spoken question takes, so the agent already has what it read. `nil` with no session.
            askSession: { boardID, question, islandID in
                await sessions.askBoardAgent(question, onBoard: boardID, islandID: islandID)
            },
            resolveFallback: { boardID in
                await routes.fallback(for: sessions.boards.first(where: { $0.id == boardID }))
            },
            resolveRepair: { boardID in
                await routes.repairRoute(for: sessions.boards.first(where: { $0.id == boardID }))
            },
            // Returns only a validated, locally served MP4.
            videoRenderer: { brief in await routes.renderVideo(brief) },
            runner: { request, credential, authorize, onChunk in
                await AuthoringRunner.run(request, credential: credential, client: http,
                                          authorize: authorize, onChunk: onChunk)
            },
            followUpRunner: { request, credential, authorize, onChunk in
                await AuthoringRunner.run(request, credential: credential, client: http,
                                          authorize: authorize, onChunk: onChunk)
            }
        )
        authoring.trace = { Trace.line($0) }
        // Clicks are turns: the voice model takes them; an island is authored directly only with no conversation.
        let painterRegistry = registry
        let followUps = FollowUpDriver(
            registry: registry,
            authoring: authoring,
            workingIslands: workingIslands,
            record: { signal, anchor, boardID in
                try signalLedger?.record(signal, anchor: anchor, boardID: boardID,
                                         repoPath: repoPath(boardID))
            },
            sendTurn: { question, context, islandID, blockID in
                await voice.sendUserTurn(question, context: context, originIslandID: islandID,
                                         originBlockID: blockID, source: .click, pressed: nil)
            },
            // With Talk off, the click goes to the text-only pipeline so Jev decides.
            sendTypedTurn: { question, context, islandID, blockID, boardID in
                await sendClickAsTypedTurn(question, context, islandID, blockID, boardID)
            },
            // An answer whose report named no medium is authored at once; Jev is asked in parallel about a video.
            askJev: { request in await routes.askJev(request) },
            focusIsland: { boardID, islandID in
                guard let coordinator = painterRegistry.coordinator(for: boardID) else { return }
                // Into view without taking input.
                coordinator.canvas.show(Address(surface: islandID))
            }
        )
        // The deep run's queued questions resume the same agent session.
        followUps.resumeDeepRun = { run, message in
            sessions.resumeDeepRun(taskID: run.taskID, message: message)
        }
        return (authoring, followUps)
    }

    public static func installKnowledgeSummary(on authoring: AuthoringCoordinator,
                                                memoryStore: (any WorkingMemoryStore)?) {
        authoring.knowledgeSummary = { boardID in
            (try? memoryStore?.load(boardID: boardID))?.disk
        }
    }
}

@MainActor
public protocol WalkSpeaking: AnyObject {
    var walkSpeaker: any Speaker { get }
}

@MainActor
public enum StagingAssembly {
    public static func factory(registry: CanvasCoordinatorRegistry, walkRegistry: WalkRegistry,
                                whiteboardProcess: WhiteboardProcessIntent,
                                boardContextProvider: BoardContextProvider, sources: any BoardSnapshotSources,
                                sessions: any SessionHosting, speaker voice: any WalkSpeaking) -> BoardStagingFactory {
        let factory = BoardStagingFactory(
            registry: registry, walkRegistry: walkRegistry, whiteboardProcess: whiteboardProcess,
            boardContextProvider: boardContextProvider,
            sources: sources,
            speaker: { [voice] in voice.walkSpeaker },
            openTasks: { [weak sessions] boardID in
                guard let sessions else { return [] }
                let islands = Set(registry.contextMirror(for: boardID)?.snapshot().objects
                    .filter { $0.kind == .island }.map(\.id) ?? [])
                let labels = Dictionary(sessions.boardTasks.tasks(boardID: boardID).map { ($0.id, $0.label) },
                                        uniquingKeysWith: { first, _ in first })
                return AppBoardStateProvider.openTasks(sessions.workTasks, runs: sessions.workRuns,
                                                       boardID: boardID, islandsOnBoard: islands,
                                                       taskLabels: labels)
            })
        // Tasks are read into each turn's board; the turn's route is applied after its plan.
        factory.boardTasks = { [weak sessions] boardID in sessions?.boardTasks.openTasks(boardID: boardID) ?? [] }
        factory.taskRouter = { [weak sessions] boardID, route, instruction, islands, turn in
            guard let store = sessions?.boardTasks else { return }
            switch route {
            case let .join(id, _):
                store.apply(turn: turn, boardID: boardID, join: id, open: nil, instruction: instruction,
                            islandIDs: islands)
            case let .new(id, label):
                store.apply(turn: turn, boardID: boardID, join: nil, open: (id, label), instruction: instruction,
                            islandIDs: islands)
            case .none:
                store.apply(turn: turn, boardID: boardID, join: nil, open: nil, instruction: instruction,
                            islandIDs: islands)
            }
            // The drawing stays at board level.
            guard let taskID = route.taskID, let canvas = registry.coordinator(for: boardID),
                  let reason = BoardTask.whiteboardLinkReason(words: instruction, drawing: canvas.drawingPeriod,
                                                              drawingEndedAt: canvas.drawingPeriodEndedAt),
                  store.linkWhiteboard(to: taskID, boardID: boardID) else { return }
            Trace.line("task whiteboard linked task=\(BoardTaskStore.traceID(taskID)) reason=\(reason)")
        }
        return factory
    }
}

/// Every process answer autoplays.
@MainActor
public struct WalkScriptAdopter {
    private let registry: CanvasCoordinatorRegistry
    private let whiteboardProcess: WhiteboardProcessIntent
    private let staging: BoardStagingFactory
    /// The Mac's asks the `entire graph` CLI on an expand; other hosts pass one over `NoCodeGraph`.
    private let makeDrawer: @MainActor (UUID) -> any CanvasDrawing

    public init(registry: CanvasCoordinatorRegistry, whiteboardProcess: WhiteboardProcessIntent,
                staging: BoardStagingFactory, makeDrawer: @escaping @MainActor (UUID) -> any CanvasDrawing) {
        self.registry = registry
        self.whiteboardProcess = whiteboardProcess
        self.staging = staging
        self.makeDrawer = makeDrawer
    }

    public func stopExperiment(boardID: UUID) async {
        await staging.walkPlayer(for: boardID).stop()
    }

    public func adoptExperiment(_ script: WalkScript, boardID: UUID) async {
        let registry = registry
        let drawer = makeDrawer(boardID)
        await staging.walkPlayer(for: boardID).adopt(script, drawer: drawer, live: {
            await MainActor.run { registry.coordinator(for: boardID)?.document }
        }, autoplay: false, startOver: false)
    }

    public func experimentAction(_ action: String, root: Address, boardID: UUID) async {
        let player = staging.walkPlayer(for: boardID)
        if action == "reset" {
            await player.rewind(root: root)
        } else if action == "step" || action == "play" {
            _ = await player.playNext(root: root, continuous: action == "play")
        }
    }

    public func adoptWalkScript(_ script: WalkScript, boardID: UUID, startOver: Bool) async {
        let registry = registry
        let drawer = makeDrawer(boardID)
        // A script from a turn that no longer owns the picture is dropped.
        let op = script.operation.map { String($0.uuidString.prefix(8)).lowercased() } ?? "none"
        guard whiteboardProcess.owns(script.operation, boardID: boardID) else {
            let now = whiteboardProcess.currentOperation(boardID: boardID)
                .map { String($0.uuidString.prefix(8)).lowercased() } ?? "none"
            Trace.line("walk stale-writer dropped turn=\(op) walk=\(script.walk.root.traceName) part=script"
                       + " current=\(now) board=\(boardID.uuidString.prefix(8)) reason=a newer turn took the picture")
            TraceEvents.decision("walk_skipped", ["reason": .string("stale_turn")])
            return
        }
        // While another turn holds the floor with the walk paused, the script waits at step 1.
        let pausingTurn = whiteboardProcess.pausingTurn(boardID: boardID).flatMap { $0 == script.operation ? nil : $0 }
        var autoplay = whiteboardProcess.takeScriptAutoplay(boardID: boardID, operation: script.operation)
        // A chat replay adopts the walk without playing it; the tour plays it later.
        if ChatReplayBoards.shared.isReplaying(boardID) {
            autoplay = false
            ChatReplayBoards.shared.noteWalk(root: script.walk.root.traceName, board: boardID)
        }
        Trace.line("walk script adopted board=\(boardID.uuidString.prefix(8)) steps=\(script.steps.count)"
                   + " autoplay=\(autoplay) startOver=\(startOver) op=\(op) root=\(script.walk.root.traceName)")
        TraceEvents.decision("walk_adopted", [
            "steps": .int(script.steps.count), "autoplay": .bool(autoplay), "start_over": .bool(startOver),
            "paused_by_turn": .bool(pausingTurn != nil), "replaying": .bool(ChatReplayBoards.shared.isReplaying(boardID)),
        ])
        let pack = PresentationSkillRegistry.shared.packWalk(board: boardID)
            .flatMap { PresentationSkillRegistry.shared.skill($0.skill) }?.presentation
        let player = staging.walkPlayer(for: boardID)
        await player.adopt(script, drawer: drawer, live: {
            await MainActor.run { registry.coordinator(for: boardID)?.document }
        }, autoplay: autoplay, startOver: startOver, pack: pack)
        if let pausingTurn { await player.notePausedByTurn(root: script.walk.root, turn: pausingTurn) }
    }
}
