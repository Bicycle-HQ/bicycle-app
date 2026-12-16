import Base
import Runtime
import KnowledgeBase
import Perceive
import Compose
import Stage
import VoiceTurn
import Work
import CanvasAssembly
import Foundation

/// The rules are the modules' (`AuthoringLanePlan`, `MemoryModelPlan`, `IslandRepairPlan`); this reads settings and supplies accounts.
enum AppRoutes {
    /// `nonisolated`: `WorkingMemoryPass` reads it off the main actor.
    nonisolated static func authoringCredential(tuning: VoiceTuningSettings = AppSettings.current) -> VoiceCredential? {
        AuthoringLanePlan.credential(settings: tuning, accounts: AppRouteAccounts())
    }

    /// Every closure reads settings per call, so a changed memory model or RAG switch takes effect on the next job without a relaunch.
    nonisolated static func workingMemoryWiring(ledger: (any ConversationLedger)?,
                                                registry: CanvasCoordinatorRegistry,
                                                boardRetrieval: BoardRetrievalIndex? = nil,
                                                boardDocuments: (any BoardDocumentStore)? = nil) -> WorkingMemoryWiring {
        WorkingMemoryWiring(
            config: { WorkingMemoryConfig(settings: AppSettings.current, retrievalEnabled: AppSettings.retrievalEnabled) },
            route: { board in await AppRoutes.workingMemoryRoute(for: board) },
            resolveFallback: { board in await AppRoutes.authoringFallback(for: board) },
            ledger: ledger,
            boardItems: WorkingMemoryPass.boardItems(from: registry),
            boardRetrieval: boardRetrieval,
            boardDocuments: boardDocuments,
            boardMemoryPlan: { board in
                board.flatMap { ArchivistPlan.boardMemory(settings: AppSettings.current, board: $0) }
            },
            jevEndpoint: { AppRoutes.jevEndpoint() },
            // A status command that times out under load is asked again (three times, 3 s apart), not read as signed out.
            knowledgeBaseAgentAvailable: { harness in
                let binary = await Task.detached(priority: .utility) { AgentProbe.executable(harness) }.value
                guard let binary else {
                    Trace.line("kb agent check: \(harness.rawValue) is not installed")
                    return false
                }
                // Onboarding has no sign-in check for Cursor: installed counts.
                if harness == .cursor { return true }
                switch await AgentProbe.signIn(harness, binary: binary, attempts: 3, pause: 3) {
                case .signedIn:
                    return true
                case .signedOut:
                    Trace.line("kb agent check: \(harness.rawValue) is not signed in")
                    return false
                case .unknown:
                    Trace.line("kb agent check: \(harness.rawValue) sign-in probe gave no answer after 3 attempts")
                    return false
                }
            },
            codeGraph: AppRoutes.codeGraphUpdate,
            knowledgeBasePlan: { board in KnowledgeBasePlan.resolve(settings: AppSettings.current, board: board) },
            buildTargets: AppRoutes.buildTargets,
            neighbours: AppRoutes.graphNeighbours
        )
    }

    /// Nil while the own endpoint is incomplete.
    nonisolated static func jevEndpoint() -> JevEndpoint? {
        SystemOneConfiguration.current.resolvedEndpoint
    }

    @MainActor static func workingMemoryRoute(for board: Board?) async -> MemoryRoute? {
        await MemoryModelPlan.route(for: board, settings: AppSettings.current, accounts: AppRouteAccounts())
    }

    @MainActor static func authoringFallback(for board: Board?) async -> ModelFallbackRoute? {
        await AuthoringLanePlan.fallback(for: board, settings: AppSettings.current, accounts: AppRouteAccounts())
    }

    @MainActor static func authoringRepairRoute(for board: Board?) async -> AuthoringCoordinator.RepairRoute {
        await IslandRepairPlan.route(AppSettings.islandRepair, board: board, accounts: AppRouteAccounts())
    }

    @MainActor static func authoringAuthorize() -> ModelCall.Authorize? {
        AuthoringLanePlan.authorize(settings: AppSettings.current, accounts: AppRouteAccounts())
    }
}

/// Stateless: each member reads when it is called.
struct AppRouteAccounts: RouteAccounts {
    func claude() -> VoiceCredential? { CredentialSources.claude(in: CredentialSources.standard()) }

    func claudeSubscription() -> VoiceCredential? {
        CredentialSources.claudeSubscription(in: CredentialSources.standard())
    }

    func openAIKey() -> VoiceCredential? { CredentialSources.openAIKey(in: CredentialSources.standard()) }

    func authoringEndpointKey() -> String? { EndpointKey(lane: .authoring).load() }

    func chatGPTConnected() async -> Bool { await ChatGPTVoiceAccount.shared.isConnected() }

    var chatGPTAuthorize: ModelCall.Authorize {
        { request in
            var urlRequest = request.urlRequest
            try await ChatGPTVoiceAccount.shared.authorize(&urlRequest)
            request = HTTPRequest(urlRequest)
        }
    }
}

@MainActor
struct AppRecognitionKeywords: RecognitionKeywordSource {
    var generalKeywords: [String] { AppSettings.recognitionKeywords }

    func boardServerNames(harness: HarnessID, cwd: String) -> [String] {
        ConnectedApps.shared.boardServerNames(harness: harness, cwd: cwd)
    }

    func refreshBoard(harness: HarnessID, cwd: String) {
        ConnectedApps.shared.refreshBoard(harness: harness, cwd: cwd)
    }
}

/// Stateless: each member reads when it is called.
struct AppAuthoringRoutes: AuthoringAppRoutes {
    nonisolated func credential() -> VoiceCredential? { AppRoutes.authoringCredential() }

    nonisolated func model() -> String { AuthoringLanePlan.model(settings: AppSettings.current) }

    nonisolated var authoringEnabled: Bool { AppSettings.current.authoringEnabled }

    func authorize() -> ModelCall.Authorize? { AppRoutes.authoringAuthorize() }

    func fallback(for board: Board?) async -> ModelFallbackRoute? {
        await AppRoutes.authoringFallback(for: board)
    }

    func repairRoute(for board: Board?) async -> AuthoringCoordinator.RepairRoute {
        await AppRoutes.authoringRepairRoute(for: board)
    }

    nonisolated func renderVideo(_ brief: VideoBrief) async -> Result<VideoAsset, VideoRenderFailure> {
        await CanvasVideoRenderer.render(brief)
    }

    nonisolated func askJev(_ request: JevMediaRequest) async -> JevMediaAnswers? {
        await JevMediaRouter.ask(request)
    }
}
