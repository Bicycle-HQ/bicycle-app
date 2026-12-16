import Base
import Runtime
import KnowledgeBase
import Perceive
import Stage
import Work
import Foundation

@MainActor
package protocol VoiceSeams: AnyObject {
    var onTurnRecorded: (@MainActor (ConversationScope, Bool) -> Void)? { get set }
    var onSpeechCut: (@MainActor (LoopIsland.HoldReason) -> Void)? { get set }
    var resolveConversationScope: ((AgentSession) -> ConversationScope)? { get set }
    var activeBoardID: (@MainActor () -> UUID?)? { get set }
    var resolveRecognitionKeywords: ((ConversationScope) -> [String])? { get set }
    var inFlightSummary: (@MainActor (AgentSession) -> String?)? { get set }
    var recentlyFinishedTask: (@MainActor (AgentSession) -> UUID?)? { get set }
    var boardStateProvider: ((UUID?) -> any BoardStateProvider)? { get set }
    var planStaging: ((UUID?) -> any PlanStaging)? { get set }
    var lookupDispatcher: (@MainActor @Sendable (
        AgentSession, ConfirmedBrief, LookupVerb
    ) async throws -> VoiceDispatchDisposition)? { get set }
    var backgroundTaskCanceller: (@MainActor @Sendable (AgentSession, String, Bool, UUID?) async throws -> Void)? { get set }
    var recallDispatcher: (@MainActor @Sendable (AgentSession, String) async -> UUID?)? { get set }
    var recallCanceller: (@MainActor @Sendable (UUID) async -> Bool)? { get set }
    var backgroundTaskRerouter: (
        @MainActor @Sendable (AgentSession, UUID?, BackgroundRoutePreference, UUID?) async throws -> Void
    )? { get set }
    var browserTabOpener: (@MainActor @Sendable (AgentSession, String) async throws -> Void)? { get set }
    var islandPresenter: (@MainActor @Sendable (AgentSession, PresentationRequest, [ConversationMessage]) async -> Void)? { get set }
    var whiteboardPresenter: (@MainActor @Sendable (AgentSession, PresentationRequest, [ConversationMessage]) async -> Void)? { get set }
    var recordComprehensionSignal: (@Sendable (ComprehensionSignal, Anchor, UUID) throws -> Void)? { get set }
    var latestGuess: (@Sendable (UUID) -> ComprehensionCheck.Prior?)? { get set }
}

@MainActor
package struct VoiceSeamTargets {
    package let manager: SessionManager
    package let dispatch: DispatchService
    package let backgroundTasks: BackgroundTaskControl
    package let browserTabs: BrowserTabOpener
    package let narrator: LoopNarrator
    package let presenter: VoiceTurnPresenter
    package let staging: BoardStagingFactory
    package let signals: SignalLedger?
    package let keywords: any RecognitionKeywordSource

    package init(manager: SessionManager, dispatch: DispatchService, backgroundTasks: BackgroundTaskControl,
                 browserTabs: BrowserTabOpener, narrator: LoopNarrator, presenter: VoiceTurnPresenter,
                 staging: BoardStagingFactory, signals: SignalLedger?, keywords: any RecognitionKeywordSource) {
        self.manager = manager
        self.dispatch = dispatch
        self.backgroundTasks = backgroundTasks
        self.browserTabs = browserTabs
        self.narrator = narrator
        self.presenter = presenter
        self.staging = staging
        self.signals = signals
        self.keywords = keywords
    }
}

/// `AppModel`'s `[weak self]` became a weak capture of the module object, which lives as long as the app.
@MainActor
package enum VoiceSeamWiring {
    package static func install(on voice: some VoiceSeams, _ targets: VoiceSeamTargets) {
        let manager = targets.manager
        let dispatch = targets.dispatch
        let backgroundTasks = targets.backgroundTasks
        let browserTabs = targets.browserTabs
        let narrator = targets.narrator
        let presenter = targets.presenter
        let staging = targets.staging
        let keywords = targets.keywords
        let signalLedger = targets.signals

        // The rule lives in `SessionManager`.
        voice.resolveConversationScope = { [weak manager] session in
            guard let manager else { return .session(id: session.sessionID) }
            return manager.conversationScope(for: session)
        }
        voice.activeBoardID = { [weak manager] in manager?.selectedBoard?.id }
        // The board's keywords, then the general ones.
        voice.resolveRecognitionKeywords = { [weak manager] scope in
            let board = scope.boardID.flatMap { id in manager?.boards.first { $0.id == id } }
            let harness = board.flatMap { manager?.keywordHarness(forSessionID: $0.sessionID) }
            return RecognitionKeywords.resolve(board: board, harness: harness, source: keywords)
        }
        voice.boardStateProvider = { [weak staging] boardID in
            staging?.boardStateProvider(for: boardID) ?? EmptyBoardStateProvider()
        }
        voice.planStaging = { [weak staging] boardID in
            staging?.planStaging(for: boardID) ?? NoPlanStaging()
        }
        // A yes referring back to a just-finished task goes out so routeDispatch can resume it.
        voice.recentlyFinishedTask = { [weak manager] session in
            // A refine is sent to the finished task, never to another still running.
            guard let manager else { return nil }
            return manager.lookups.lastFinishedTask(in: manager.conversationScope(for: session))?.id
        }
        voice.inFlightSummary = { [weak dispatch] session in
            dispatch?.inFlightSummary(for: session)
        }
        // Names a default-named board after its first turn and runs the memory manager's L1 check.
        voice.onTurnRecorded = { [weak manager] scope, replied in
            manager?.noteTurnRecorded(scope: scope, replied: replied)
        }
        // A barge-in stops the narrated loop and holds every whiteboard walk before the turn starts.
        voice.onSpeechCut = { [weak narrator, weak staging] reason in
            narrator?.speechCut(reason)
            guard reason == .bargeIn, let players = staging?.walkPlayers(except: nil) else { return }
            for player in players { Task { await player.hold(reason: "bargeIn") } }
        }
        // Off the main actor, where `manager.boards` cannot be read, so the board comes from the durable store.
        let boardStore = BoardStore()
        let repoPathOffActor: @Sendable (UUID) -> String? = { boardID in
            try? boardStore.loadAll().first { $0.id == boardID }?.cwd
        }
        voice.recordComprehensionSignal = { signal, anchor, boardID in
            try signalLedger?.record(signal, anchor: anchor, boardID: boardID,
                                     repoPath: repoPathOffActor(boardID))
        }
        // The board's most recent committed guess, as the check's prior.
        voice.latestGuess = { boardID in
            try? signalLedger?.latestGuess(boardID: boardID)
        }
        voice.lookupDispatcher = { [weak dispatch] session, confirmed, verb in
            guard let dispatch else {
                Trace.line("lookup dispatcher cancelled op=\(confirmed.operationID?.uuidString ?? "none"): dispatch service gone")
                throw CancellationError()
            }
            return try dispatch.dispatch(session: session, confirmed: confirmed, verb: verb)
        }
        voice.recallDispatcher = { [weak backgroundTasks] session, question in
            backgroundTasks?.recall(question, from: session)
        }
        voice.recallCanceller = { [weak backgroundTasks] runID in
            backgroundTasks?.cancelRecall(runID) ?? false
        }
        voice.backgroundTaskCanceller = { [weak backgroundTasks] session, target, quietTurn, operationID in
            guard let backgroundTasks else { throw CancellationError() }
            backgroundTasks.cancelBackgroundTask(named: target, in: session, quietTurn: quietTurn,
                                                 operationID: operationID)
        }
        voice.backgroundTaskRerouter = { [weak backgroundTasks] session, task, route, operationID in
            guard let backgroundTasks else { throw CancellationError() }
            backgroundTasks.rerouteBackgroundTask(task: task, to: route, in: session, operationID: operationID)
        }
        voice.browserTabOpener = { [weak browserTabs] session, site in
            guard let browserTabs else { throw CancellationError() }
            browserTabs.openBrowserTab(site: site, in: session)
        }
        voice.islandPresenter = { [weak presenter] session, request, turns in
            presenter?.presentIsland(session: session, request: request, turns: turns)
        }
        voice.whiteboardPresenter = { [weak presenter] session, request, turns in
            presenter?.presentWhiteboard(session: session, request: request, turns: turns)
        }
    }
}
