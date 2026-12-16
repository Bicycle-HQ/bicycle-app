import Foundation
import Synchronization
import Base
import RuntimeCore
import KnowledgeBase
import Compose
import Stage
import VoiceTurn

final class EngineSettingsBox: Sendable {
    private let value: Mutex<CoreAssemblerSettings>
    init(_ settings: CoreAssemblerSettings) { value = Mutex(settings) }
    var current: CoreAssemblerSettings {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

struct EngineAuthoringRoutes: AuthoringAppRoutes {
    let settings: EngineSettingsBox

    nonisolated func credential() -> VoiceCredential? { settings.current.credential }
    nonisolated func model() -> String { settings.current.model }
    nonisolated var authoringEnabled: Bool { true }
    func authorize() -> ModelCall.Authorize? { nil }
    func fallback(for board: Board?) async -> ModelFallbackRoute? { nil }
    func repairRoute(for board: Board?) async -> AuthoringCoordinator.RepairRoute { .authorModel }
    nonisolated func renderVideo(_ brief: VideoBrief) async -> Result<VideoAsset, VideoRenderFailure> {
        .failure(.unavailable)
    }
    nonisolated func askJev(_ request: JevMediaRequest) async -> JevMediaAnswers? { nil }
}

/// Adds the engine's boards so a session id the engine minted resolves to its board's conversation.
@MainActor
final class EngineSessions: SessionHosting {
    let host: any SessionHosting
    private var opened: [Board] = []

    init(host: any SessionHosting) { self.host = host }

    func open(_ boardID: UUID) {
        guard !boards.contains(where: { $0.id == boardID }) else { return }
        opened.append(Board(id: boardID, name: "Board", cwd: "", target: .headless(agent: .claude, sessionID: boardID)))
    }

    var boards: [Board] { host.boards + opened }
    var boardTasks: BoardTaskStore { host.boardTasks }
    var workTasks: [WorkTask] { host.workTasks }
    var workRuns: [WorkRun] { host.workRuns }
    func askBoardAgent(_ question: String, onBoard boardID: UUID, islandID: String?) async -> String? {
        await host.askBoardAgent(question, onBoard: boardID, islandID: islandID)
    }
    func resumeDeepRun(taskID: UUID, message: String) -> UUID? { host.resumeDeepRun(taskID: taskID, message: message) }
}

/// A typed turn is in progress from `thinking` until its reply is recorded.
@MainActor
final class EngineSpeechState: SpeechState {
    var isSpeaking: Bool { false }
    var isTurnInProgress = false
}

/// Where the decider's events go (traced) until the engine installs its event plan runner.
@MainActor
final class EngineEventHost: EventSinkHost {
    var eventSink: any EventSink = TracingEventSink()
}

struct TracingEventSink: EventSink {
    func receive(_ event: Decide.Event) {
        Trace.line("engine: decider event \(event)")
    }
}

@MainActor
final class HeldVisuals: VoiceTurnIslandOutcomes {
    private(set) var visuals: [String: PendingVisual] = [:]
    func holdVisual(_ visual: PendingVisual, islandID: String) { visuals[islandID] = visual }
    func releaseVisual(islandID: String) { visuals.removeValue(forKey: islandID) }
}

@MainActor
final class NoSpokenTurns: ClickTurns {
    func sendUserTurn(_ text: String, context: String?, originIslandID: String?, originBlockID: String?,
                      source: Decide.TurnSource, pressed: AskPress?) async -> Bool {
        false
    }
}

/// The handler is set after the engine is built: the ledger is made before the engine can capture itself.
final class RowRelay: Sendable {
    private let handler = Mutex<(@Sendable (MemoryConversationLedger.Row) -> Void)?>(nil)
    func set(_ handler: @escaping @Sendable (MemoryConversationLedger.Row) -> Void) {
        self.handler.withLock { $0 = handler }
    }
    func forward(_ row: MemoryConversationLedger.Row) {
        handler.withLock { $0 }?(row)
    }
}
