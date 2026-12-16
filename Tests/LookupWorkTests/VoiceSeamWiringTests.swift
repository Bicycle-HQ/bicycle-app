import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Compose
@testable import Stage
@testable import Perceive
@testable import Work
@testable import CanvasAssembly
@testable import TestSupport

// VOI-232 (Task 16b): the voice's seams and the session manager's seams
// were closures installed in AppModel's init. They are installed by
// `VoiceSeamWiring` and `SessionWiring` now, forwarding to the modules that
// hold the bodies. These pin what each seam did before the move.

@MainActor
private final class FakeVoiceSeams: VoiceSeams {
    var onTurnRecorded: (@MainActor (ConversationScope, Bool) -> Void)?
    var onSpeechCut: (@MainActor (LoopIsland.HoldReason) -> Void)?
    var resolveConversationScope: ((AgentSession) -> ConversationScope)?
    var activeBoardID: (@MainActor () -> UUID?)?
    var resolveRecognitionKeywords: ((ConversationScope) -> [String])?
    var inFlightSummary: (@MainActor (AgentSession) -> String?)?
    var recentlyFinishedTask: (@MainActor (AgentSession) -> UUID?)?
    var boardStateProvider: ((UUID?) -> any BoardStateProvider)?
    var planStaging: ((UUID?) -> any PlanStaging)?
    var lookupDispatcher: (@MainActor @Sendable (
        AgentSession, ConfirmedBrief, LookupVerb
    ) async throws -> VoiceDispatchDisposition)?
    var backgroundTaskCanceller: (@MainActor @Sendable (AgentSession, String, Bool, UUID?) async throws -> Void)?
    var recallDispatcher: (@MainActor @Sendable (AgentSession, String) async -> UUID?)?
    var recallCanceller: (@MainActor @Sendable (UUID) async -> Bool)?
    var backgroundTaskRerouter: (
        @MainActor @Sendable (AgentSession, UUID?, BackgroundRoutePreference, UUID?) async throws -> Void
    )?
    var browserTabOpener: (@MainActor @Sendable (AgentSession, String) async throws -> Void)?
    var islandPresenter: (@MainActor @Sendable (AgentSession, PresentationRequest, [ConversationMessage]) async -> Void)?
    var whiteboardPresenter: (@MainActor @Sendable (AgentSession, PresentationRequest, [ConversationMessage]) async -> Void)?
    var recordComprehensionSignal: (@Sendable (ComprehensionSignal, Anchor, UUID) throws -> Void)?
    var latestGuess: (@Sendable (UUID) -> ComprehensionCheck.Prior?)?
}

@MainActor
private final class FakeSessionVoice: SessionVoice {
    var calls: [String] = []
    var canTake = true
    func announceOutcome(_ card: OutcomeCard, boardID: UUID?) async { calls.append("completion") }
    func discardTypedTurns(sessionID: String) { calls.append("discard \(sessionID)") }
    func endConversation(boundTo sessionID: String) async { calls.append("end \(sessionID)") }
    func endConversationIfNoLongerSelected(_ selected: String?) async { calls.append("selected \(selected ?? "nil")") }
    func takeTypedTurn(_ text: String, session: AgentSession, repoPath: String) async {
        calls.append("typed \(text) \(repoPath)")
    }
    func canTakeTypedTurn(repoPath: String) -> Bool { canTake }
}

@MainActor
private final class Transfers: TransferRecording {
    var sources: [String] = []
    func recordTransfer(lane: DebugLineLane, source: String, destination: String, fields: [(String, String)]) {
        sources.append(source)
    }
}

@MainActor
private final class SheetHost: DispatchHost {
    var settings = VoiceTuningSettings(firstChunkCharacters: 40)
    var lineLane: TurnLane?
    func speakAside(for session: AgentSession?, lane: TurnLane?, as kind: SpeechKind, _ line: String) {}
    func recordTransfer(lane: DebugLineLane, source: String, destination: String, fields: [(String, String)]) {}
    func confirmLookupDispatch(choice: DispatchChoice, operationID: UUID?) {}
    func resolveDispatch(session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb,
                                  fallback: DispatchChoice, request: BackgroundRouteRequest,
                                  pendingOperationID: UUID?) {}
    func completeHeldDispatch(session: AgentSession, pending: PendingDispatchBrief,
                              route: BackgroundRoutePreference) {}
    func resolveBackgroundRoute(brief: String, verb: LookupVerb, fallback: DispatchChoice,
                                request: BackgroundRouteRequest, cwd: String) async
        -> (choice: DispatchChoice, source: String) { (fallback, "fallback") }
    func preferredBackgroundModel(for familyID: String) -> String { familyID }
    func dispatchSheetChanged() {}
    func routeQuestionHeldChanged(_ held: Bool) {}
}

@MainActor
private struct Keywords: RecognitionKeywordSource {
    var generalKeywords: [String] { ["Canvas"] }
    func boardServerNames(harness: HarnessID, cwd: String) -> [String] { [] }
    func refreshBoard(harness: HarnessID, cwd: String) {}
}

@MainActor
private final class NoDrawing: WhiteboardDrawing {
    nonisolated func draw(_ request: PresentationRequest) async -> UUID? { nil }
}

@MainActor
private struct Fixture {
    let manager: SessionManager
    let dispatch: DispatchService
    let targets: VoiceSeamTargets
    let session: AgentSession

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-seams-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        manager = SessionManager(boardStore: BoardStore(directory: dir),
                                 lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) }))
        dispatch = DispatchService(manager: manager, wording: DispatchWordingAssembly())
        let launcher = DispatchLauncher(manager: manager, service: dispatch)
        let registry = CanvasCoordinatorRegistry()
        let authoring = AuthoringCoordinator(
            registry: registry,
            credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let islands = WorkingIslandDriver(registry: registry)
        let followUps = FollowUpDriver(registry: registry, authoring: authoring, workingIslands: islands)
        let narrator = LoopNarrator(registry: registry)
        let outcomes = IslandOutcomeHandler(
            manager: manager, workingIslands: islands, registry: registry,
            previewHandoffs: PreviewHandoffDriver(registry: registry, supervisor: ServeSupervisor(launcher: FakeServeLauncher()), approvals: CommandApprovals(load: { [] }, save: { _ in })), followUps: followUps,
            reportStore: ReportStore(), loops: narrator,
            reports: ReportDelivery(registry: registry, reportStore: ReportStore(),
                                    consents: ConsentWiring(manager: manager, consents: ConsentCoordinator(),
                                                            voice: QuietConsent())))
        let context = BoardContextProvider(registry: registry)
        targets = VoiceSeamTargets(
            manager: manager, dispatch: dispatch,
            backgroundTasks: BackgroundTaskControl(manager: manager, service: dispatch, launcher: launcher),
            browserTabs: BrowserTabOpener(manager: manager, canvases: RegistryBrowserTabCanvases(registry: registry)),
            narrator: narrator,
            presenter: VoiceTurnPresenter(manager: manager, followUps: followUps, authoring: authoring,
                                          outcomes: outcomes, boardContext: context, registry: registry,
                                          whiteboard: NoDrawing()),
            staging: BoardStagingFactory(registry: registry, walkRegistry: WalkRegistry(),
                                         whiteboardProcess: WhiteboardProcessIntent(), boardContextProvider: context,
                                         sources: AppBoardSnapshotSources(),
                                         speaker: { NoSpeaker() }, openTasks: { _ in [] }),
            signals: nil, keywords: Keywords())
        let json = """
        [{"pid":123,"cwd":"/repo","kind":"interactive","sessionId":"main-1","name":"scooter","status":"idle"}]
        """
        session = try JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
    }
}

@MainActor
private final class QuietConsent: ConsentVoice {
    var permissions: PermissionBroker?
    var consents: ConsentCoordinator?
    var runForPermissionToken: ((String) -> WorkRun?)?
    func silencePermissionQuestion(_ requestID: String) {}
    func speakPermissionQuestion(_ text: String, owner: String?) async {}
    func speakNotice(_ text: String, urgency: Urgency, lane: TurnLane,
                     scope: ConversationScope?, owner: String?) async {}
    func armConsentQuestion(_ consent: ConsentCoordinator.Consent, typedScope: ConversationScope?) async -> Bool {
        false
    }
    func withdrawConsentQuestion(_ id: String) {}
    func announceAgentQuestion(_ question: AgentQuestion, boardID: UUID) {}
}

private actor NoSpeaker: Speaker {
    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard { Heard(playbacks: []) }
}

@MainActor
@Suite("VoiceSeamWiring and SessionWiring")
struct VoiceSeamWiringTests {

    @Test("every voice seam is installed, and the scope, keyword, task and in-flight seams answer as before")
    func voiceSeams() throws {
        let f = try Fixture()
        let voice = FakeVoiceSeams()
        VoiceSeamWiring.install(on: voice, f.targets)

        #expect(voice.onTurnRecorded != nil && voice.onSpeechCut != nil && voice.activeBoardID != nil)
        #expect(voice.boardStateProvider != nil && voice.planStaging != nil && voice.lookupDispatcher != nil)
        #expect(voice.backgroundTaskCanceller != nil && voice.recallDispatcher != nil && voice.recallCanceller != nil)
        #expect(voice.backgroundTaskRerouter != nil)
        #expect(voice.browserTabOpener != nil && voice.islandPresenter != nil)
        #expect(voice.whiteboardPresenter != nil && voice.recordComprehensionSignal != nil && voice.latestGuess != nil)

        #expect(voice.resolveConversationScope?(f.session) == .session(id: "main-1"))
        #expect(voice.resolveRecognitionKeywords?(.session(id: "main-1")) == ["Canvas"],
                "no board: the general keywords")
        #expect(voice.recentlyFinishedTask?(f.session) == nil)
        #expect(voice.inFlightSummary?(f.session) == nil)

        f.dispatch.pending = (f.session, PendingDispatchBrief(typed: "check the build"), .claude)
        let summary = try #require(voice.inFlightSummary?(f.session))
        #expect(summary.contains("A research request is awaiting the person's choice, not running yet:\ncheck the build"))
        #expect(voice.activeBoardID?() == nil)
    }

    @Test("a typed message goes to the voice on the session's checkout, and a deleted board's conversation is discarded then ended")
    func sessionSeams() async throws {
        let f = try Fixture()
        let voice = FakeSessionVoice()
        let transfers = Transfers()
        SessionWiring.install(manager: f.manager, voice: voice, dispatch: f.dispatch, transfers: transfers)

        f.manager.typedTurn?("hello", f.session)
        #expect(await waitUntil(3) { @MainActor in voice.calls == ["typed hello /repo"] })
        #expect(f.manager.typedTurnsAvailable?(f.session) == true)

        f.manager.endConversationForSession?("main-1")
        #expect(voice.calls.dropFirst().first == "discard main-1", "discarded synchronously")
        #expect(await waitUntil(3) { @MainActor in voice.calls.last == "end main-1" })

        f.manager.onWorkingMemorySeeded?(UUID(), 2, 100, "turn")
        #expect(await waitUntil(3) { @MainActor in transfers.sources == ["memory store"] })

        let host = SheetHost()
        f.dispatch.host = host
        f.manager.typedBriefTakesLookupLane?("check the build", .claude, f.session)
        #expect(f.dispatch.pending?.pending.brief == "check the build")
    }

    @Test("a selection change ends a conversation no longer selected")
    func selectionSeam() async throws {
        let f = try Fixture()
        let voice = FakeSessionVoice()
        SessionWiring.installBoardIndex(manager: f.manager, voice: voice, retrieval: nil, keywords: Keywords())

        f.manager.onSelectionChanged?("main-1")

        #expect(await waitUntil(3) { @MainActor in voice.calls.first?.hasPrefix("selected") == true })
    }

    @Test("a selection change tells the app which board is shown, so other boards stop speaking")
    func selectionReportsBoardShown() throws {
        let f = try Fixture()
        var shown: [UUID?] = []
        SessionWiring.installBoardIndex(manager: f.manager, voice: FakeSessionVoice(), retrieval: nil,
                                        keywords: Keywords(), boardShown: { shown.append($0) })

        f.manager.onSelectionChanged?("main-1")

        #expect(shown.count == 1)
        #expect(shown.first == .some(f.manager.selectedBoard?.id))
    }
}
