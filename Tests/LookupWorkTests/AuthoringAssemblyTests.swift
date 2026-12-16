import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import VoiceTurn
@testable import Compose
@testable import Stage
@testable import Work
@testable import CanvasAssembly
@testable import TestSupport

// VOI-232 (Task 16b): the working-island driver, the author, the follow-up
// driver and the staging factory were built with closures in AppModel's
// init. `AuthoringAssembly` and `StagingAssembly` build them now, from the
// app's routes. These pin what the closures did before the move.

private final class Routes: AuthoringAppRoutes {
    private let on = Mutex(true)
    var enabled: Bool {
        get { on.withLock { $0 } }
        set { on.withLock { $0 = newValue } }
    }
    nonisolated func credential() -> VoiceCredential? { VoiceCredential(kind: .chatGPTSubscription, token: "") }
    nonisolated func model() -> String { "claude-sonnet-5" }
    nonisolated var authoringEnabled: Bool { on.withLock { $0 } }
    func authorize() -> ModelCall.Authorize? { nil }
    func fallback(for board: Board?) async -> ModelFallbackRoute? { nil }
    func repairRoute(for board: Board?) async -> AuthoringCoordinator.RepairRoute { .authorModel }
    nonisolated func renderVideo(_ brief: VideoBrief) async -> Result<VideoAsset, VideoRenderFailure> {
        .failure(.unavailable)
    }
    nonisolated func askJev(_ request: JevMediaRequest) async -> JevMediaAnswers? { nil }
}

@MainActor
private final class Clicks: ClickTurns {
    func sendUserTurn(_ text: String, context: String?, originIslandID: String?, originBlockID: String?,
                      source: Decide.TurnSource, pressed: AskPress?) async -> Bool {
        false
    }
}

@MainActor
private final class Walks: WalkSpeaking {
    var reads = 0
    var walkSpeaker: any Speaker {
        reads += 1
        return QuietSpeaker()
    }
}

private actor QuietSpeaker: Speaker {
    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard { Heard(playbacks: []) }
}

@MainActor
@Suite("AuthoringAssembly and StagingAssembly")
struct AuthoringAssemblyTests {

    private func manager() throws -> SessionManager {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("authoring-assembly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return SessionManager(boardStore: BoardStore(directory: dir),
                              lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) }))
    }

    @Test("the author reads the authoring switch from the app's routes at each job, not once at launch")
    func authorReadsTheSwitchPerJob() throws {
        let registry = CanvasCoordinatorRegistry()
        let boardID = UUID()
        let board = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "s", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        registry.register(board, for: boardID)
        let manager = try manager()
        let routes = Routes()
        let islands = AuthoringAssembly.workingIslands(registry: registry, activity: nil, manager: manager,
                                                       routes: routes)
        let (authoring, _) = AuthoringAssembly.authoring(
            registry: registry, manager: manager, workingIslands: islands, signals: nil,
            systemPrompt: "SYSTEM", routes: routes, voice: Clicks())

        routes.enabled = false
        #expect(authoring.author(boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "Off", parentIslandID: nil, anchor: nil) == nil)
        routes.enabled = true
        #expect(authoring.author(boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "On", parentIslandID: nil, anchor: nil) != nil)
        withExtendedLifetime(board) {}
    }

    @Test("the knowledge summary is the board's stored project summary")
    func knowledgeSummary() throws {
        let registry = CanvasCoordinatorRegistry()
        let manager = try manager()
        let routes = Routes()
        let (authoring, _) = AuthoringAssembly.authoring(
            registry: registry, manager: manager,
            workingIslands: AuthoringAssembly.workingIslands(registry: registry, activity: nil, manager: manager,
                                                             routes: routes),
            signals: nil, systemPrompt: "SYSTEM", routes: routes, voice: Clicks())
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kb-summary-\(UUID().uuidString)", isDirectory: true)
        let store = FactStore(directory: root.appendingPathComponent("sessions", isDirectory: true))
        let boardID = UUID()
        _ = try store.save(WorkingMemory(boardID: boardID, repoPath: "/repo", version: 0, disk: "The project.",
                                         cache: [], updatedAt: Date(), producedByJob: "j", transcriptOffsets: [:]),
                           expectedVersion: 0)

        AuthoringAssembly.installKnowledgeSummary(on: authoring, memoryStore: store)

        #expect(authoring.knowledgeSummary?(boardID) == "The project.")
        #expect(authoring.knowledgeSummary?(UUID()) == nil)
    }

    @Test("the staging factory reads the walk speaker when a board's walk player is made")
    func stagingSpeaker() throws {
        let registry = CanvasCoordinatorRegistry()
        let walks = Walks()
        let factory = StagingAssembly.factory(
            registry: registry, walkRegistry: WalkRegistry(), whiteboardProcess: WhiteboardProcessIntent(),
            boardContextProvider: BoardContextProvider(registry: registry), reportStore: ReportStore(),
            manager: try manager(), speaker: walks)
        #expect(walks.reads == 0)
        _ = factory.walkPlayer(for: UUID())
        #expect(walks.reads == 1)
    }

    @Test("an adopted step script autoplays only when its request decided so, in the same turn")
    func walkScriptAdopter() async throws {
        let registry = CanvasCoordinatorRegistry()
        let walkRegistry = WalkRegistry()
        let process = WhiteboardProcessIntent()
        let factory = StagingAssembly.factory(
            registry: registry, walkRegistry: walkRegistry, whiteboardProcess: process,
            boardContextProvider: BoardContextProvider(registry: registry), reportStore: ReportStore(),
            manager: try manager(), speaker: Walks())
        let adopter = WalkScriptAdopter(registry: registry, whiteboardProcess: process, staging: factory)
        let boardID = UUID()
        let script = WalkScript(drawingID: "sketch", steps: (1...2).map { number in
            WalkScript.Step(key: "s\(number)", narration: "Step \(number).", ops: [], operations: [],
                            address: Address(surface: "sketch", part: "n\(number)"))
        })

        await adopter.adoptWalkScript(script, boardID: boardID, startOver: false)
        let quiet = await walkRegistry.store(for: boardID).walk(root: script.walk.root, for: .localPerson)
        #expect(quiet?.steps == script.walk.steps)
        #expect(quiet?.autoplay == false, "no request decided to play it")

        process.record(autoplay: true)
        _ = process.process(question: "how does BFS work?")
        await adopter.adoptWalkScript(script, boardID: boardID, startOver: false)
        let played = await walkRegistry.store(for: boardID).walk(root: script.walk.root, for: .localPerson)
        #expect(played?.autoplay == true)
    }
}
