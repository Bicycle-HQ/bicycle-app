import Base
import Runtime
import KnowledgeBase
import Compose
import Stage
import Work
import AssemblyCore
import Foundation

// The Mac halves of AssemblyCore's portable wiring: conformances and the Mac-only parts.

extension ConsentWiring: ConsentAnswering {}

@MainActor
package protocol SessionClickTurns: ClickTurns {
    func sendClickAsTypedTurn(_ text: String, context: String?, originIslandID: String?,
                              originBlockID: String?, pressed: AskPress?, session: AgentSession?) async -> Bool
}

extension AuthoringAssembly {
    /// Installing the ledger restores every board's past runs into `manager.lookups.runs`.
    package static func workingIslands(registry: CanvasCoordinatorRegistry, activity: ActivityRecorder?,
                                       manager: SessionManager, routes: some AuthoringAppRoutes)
        -> WorkingIslandDriver {
        // Must read `authoringEnabled` exactly as `AuthoringCoordinator.enabled` does, freshly per run, or an island never finishes.
        let driver = WorkingIslandDriver(
            registry: registry,
            activity: activity,
            authoringEnabled: { routes.authoringEnabled }
        )
        driver.stepSummarizer = { batch, brief in await StepSummarizer.haiku(batch, brief: brief) }
        manager.boardActivity = activity
        activity?.onError = { detail in Trace.line("activity ledger: \(detail)") }
        return driver
    }

    package static func authoring(
        registry: CanvasCoordinatorRegistry, manager: SessionManager, workingIslands: WorkingIslandDriver,
        signals: SignalLedger?, systemPrompt: String, routes: some AuthoringAppRoutes, voice: any ClickTurns
    ) -> (authoring: AuthoringCoordinator, followUps: FollowUpDriver) {
        let sessions = manager
        return authoring(
            registry: registry, sessions: manager, workingIslands: workingIslands, signals: signals,
            systemPrompt: systemPrompt, routes: routes, voice: voice,
            // With Talk off the click goes to the text-only pipeline so Jev decides; authored directly only when that lane cannot take it.
            sendClickAsTypedTurn: { [voice] question, context, islandID, blockID, boardID in
                guard let typed = voice as? any SessionClickTurns else { return false }
                let session = sessions.boards.first { $0.id == boardID }.flatMap { sessions.session(for: $0) }
                return await typed.sendClickAsTypedTurn(question, context: context, originIslandID: islandID,
                                                        originBlockID: blockID, pressed: nil, session: session)
            },
            http: URLSessionHTTPClient())
    }
}

extension StagingAssembly {
    package static func factory(registry: CanvasCoordinatorRegistry, walkRegistry: WalkRegistry,
                                whiteboardProcess: WhiteboardProcessIntent,
                                boardContextProvider: BoardContextProvider, reportStore: ReportStore,
                                manager: SessionManager, speaker voice: any WalkSpeaking) -> BoardStagingFactory {
        factory(registry: registry, walkRegistry: walkRegistry, whiteboardProcess: whiteboardProcess,
                boardContextProvider: boardContextProvider, sources: AppBoardSnapshotSources(reports: reportStore),
                sessions: manager, speaker: voice)
    }
}

extension WalkScriptAdopter {
    /// Its walks expand through the `entire graph` CLI.
    package init(registry: CanvasCoordinatorRegistry, whiteboardProcess: WhiteboardProcessIntent,
                 staging: BoardStagingFactory) {
        self.init(registry: registry, whiteboardProcess: whiteboardProcess, staging: staging,
                  makeDrawer: { boardID in
                      CanvasDrawer(registry: registry, boardID: boardID,
                                   journalAuthor: CollaborationRunner.journalAuthor)
                  })
    }
}

extension VoiceTurnPresenter {
    package convenience init(manager: SessionManager, followUps: FollowUpDriver, authoring: AuthoringCoordinator,
                             outcomes: IslandOutcomeHandler, boardContext: BoardContextProvider,
                             registry: CanvasCoordinatorRegistry, whiteboard: any WhiteboardDrawing) {
        self.init(sessions: manager, followUps: followUps, authoring: authoring, outcomes: outcomes,
                  boardContext: boardContext, registry: registry, whiteboard: whiteboard)
    }

    package func presentIsland(session: AgentSession, request: PresentationRequest, turns: [ConversationMessage]) {
        presentIsland(sessionID: session.sessionID, request: request, turns: turns)
    }

    package func presentWhiteboard(session: AgentSession, request: PresentationRequest,
                                   turns: [ConversationMessage]) {
        presentWhiteboard(sessionID: session.sessionID, request: request, turns: turns)
    }
}

extension IslandActionRouter {
    package convenience init(manager: SessionManager, consents: ConsentWiring, evidence: EvidenceOpener,
                             narrator: LoopNarrator, guesses: IslandGuessRecorder, followUps: FollowUpDriver) {
        self.init(sessions: manager, consents: consents, evidence: evidence, narrator: narrator, guesses: guesses,
                  followUps: followUps)
    }
}
