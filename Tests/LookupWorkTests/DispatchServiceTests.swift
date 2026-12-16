import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Runtime
@testable import Decide
@testable import Work
@testable import KnowledgeBase
@testable import CanvasAssembly
@testable import TestSupport

// VOI-232: the body of AppModel's `lookupDispatcher` closure, and the typed
// brief's lane, moved into `DispatchService`. These pin what the app did
// before the move: the brief the sheet holds, the automatic route, and the
// duplicate guard.

@MainActor
private final class FakeDispatchHost: DispatchHost {
    var settings = VoiceTuningSettings(firstChunkCharacters: 40)
    var lineLane: TurnLane?
    var spoken: [String] = []
    var spokenLanes: [TurnLane?] = []
    var transfers: [(lane: DebugLineLane, source: String, destination: String)] = []
    var automatic: [(brief: String, verb: LookupVerb, pendingOperationID: UUID?)] = []
    var confirmations: [(choice: DispatchChoice, operationID: UUID?)] = []
    var completed: [(brief: String, operationID: UUID, route: BackgroundRoutePreference)] = []
    var heldChanges: [Bool] = []
    var sheetChanges = 0
    /// Every call, in the order it was made.
    var calls: [String] = []
    /// Run at each `speakAside`, so a test can read the service's state at
    /// the moment a line is said.
    var onSpeak: (() -> Void)?

    func speakAside(for session: AgentSession?, lane: TurnLane?, as kind: SpeechKind, _ line: String) {
        calls.append("speak")
        spoken.append(line)
        spokenLanes.append(lane)
        onSpeak?()
    }
    func recordTransfer(lane: DebugLineLane, source: String, destination: String, fields: [(String, String)]) {
        calls.append("transfer")
        transfers.append((lane, source, destination))
    }
    func confirmLookupDispatch(choice: DispatchChoice, operationID: UUID?) {
        calls.append("confirm")
        confirmations.append((choice, operationID))
    }
    func resolveDispatch(session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb,
                                  fallback: DispatchChoice, request: BackgroundRouteRequest,
                                  pendingOperationID: UUID?) {
        calls.append("automatic")
        automatic.append((pending.brief, verb, pendingOperationID))
    }
    func completeHeldDispatch(session: AgentSession, pending: PendingDispatchBrief,
                              route: BackgroundRoutePreference) {
        calls.append("completeHeld")
        completed.append((pending.brief, pending.operationID, route))
    }
    func resolveBackgroundRoute(brief: String, verb: LookupVerb, fallback: DispatchChoice,
                                request: BackgroundRouteRequest, cwd: String) async
        -> (choice: DispatchChoice, source: String) { (fallback, "fallback") }
    func preferredBackgroundModel(for familyID: String) -> String { familyID }
    func dispatchSheetChanged() { sheetChanges += 1 }
    func routeQuestionHeldChanged(_ held: Bool) {
        calls.append("held=\(held)")
        heldChanges.append(held)
    }
}

/// Keeps the brief the gate confirmed, so the test can hand it to the service.
private final class ConfirmedBriefCatcher: VoiceDispatching {
    private let box = Mutex<ConfirmedBrief?>(nil)
    var caught: ConfirmedBrief? { box.withLock { $0 } }
    func dispatch(_ confirmed: ConfirmedBrief) async throws { box.withLock { $0 = confirmed } }
    func cancelBackgroundTask(named target: String) async throws {}
}

private struct AlwaysConfirm: ConfirmationClassifying {
    func classify(brief: String, reply: String) async throws -> ConfirmationDecision { .confirm }
}

@MainActor
@Suite("DispatchService")
struct DispatchServiceTests {

    private func session(id: String = "main-1", cwd: String = "/repo") -> AgentSession {
        let json = """
        [{"pid":123,"cwd":"\(cwd)","kind":"interactive","sessionId":"\(id)","name":"scooter","status":"idle"}]
        """
        return try! JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
    }

    private func manager() throws -> SessionManager {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dispatch-service-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lookups = LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) })
        return SessionManager(boardStore: BoardStore(directory: dir), lookups: lookups)
    }

    /// A brief the confirmation gate really minted, as the voice hands it over.
    private func confirmed(_ brief: String, route: [String: String] = [:]) async -> ConfirmedBrief? {
        let catcher = ConfirmedBriefCatcher()
        let gate = ConfirmationGate(classifier: AlwaysConfirm(), policy: .agentDecides,
                                    timeoutSeconds: 0, sleep: { _ in })
        let sp = await ScriptedPipeline.make([gate, DispatchSink(dispatcher: catcher), PassThroughProcessor()])
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": brief].merging(route) { _, new in new }))
        _ = await waitUntil(3) { @Sendable in catcher.caught != nil }
        return catcher.caught
    }

    @Test("the sheet's scope is the pending brief's conversation while the sheet is up, else none")
    func sheetScope() throws {
        let m = try manager()
        let service = DispatchService(manager: m, wording: DispatchWordingAssembly())
        let main = session()
        service.pending = (main, PendingDispatchBrief(typed: "check the build"), .claude)
        #expect(service.sheetScope == nil, "a pending brief with no sheet")
        service.isShowingOptions = true
        #expect(service.sheetScope == m.conversationScope(for: main))
        service.pending = nil
        #expect(service.sheetScope == nil)
    }

    @Test("a typed brief with Ask on opens the sheet holding the same brief, and starts nothing")
    func typedBriefAsks() throws {
        let host = FakeDispatchHost()
        host.settings = VoiceTuningSettings(firstChunkCharacters: 40, dispatchPolicy: .confirmEverything)
        let service = DispatchService(manager: try manager(), wording: DispatchWordingAssembly())
        service.host = host
        let main = session()

        service.typedBrief("check the build", verb: .claude, session: main)

        #expect(service.isShowingOptions)
        #expect(service.pending?.pending.brief == "check the build")
        #expect(service.pending?.pending.clearsBriefBox == true)
        #expect(service.pending?.verb == .claude)
        #expect(host.automatic.isEmpty)
        #expect(host.sheetChanges == 2, "the pending brief, then the sheet")
    }

    @Test("a typed brief with Ask off is sent with the same brief, and no sheet")
    func typedBriefSends() throws {
        let host = FakeDispatchHost()
        let service = DispatchService(manager: try manager(), wording: DispatchWordingAssembly())
        service.host = host

        service.typedBrief("check the build", verb: .codex, session: session())

        #expect(!service.isShowingOptions)
        #expect(host.automatic.map(\.brief) == ["check the build"])
        #expect(host.automatic.first?.verb == .codex)
        #expect(host.automatic.first?.pendingOperationID == service.pending?.pending.operationID)
    }

    @Test("a confirmed spoken brief is sent with no sheet, in the default Manual model mode")
    func confirmedBriefSendsWithoutASheet() async throws {
        let host = FakeDispatchHost()
        let service = DispatchService(manager: try manager(), wording: DispatchWordingAssembly())
        service.host = host
        let brief = try #require(await confirmed("who calls ProcessRunner"))

        #expect(try service.dispatch(session: session(), confirmed: brief, verb: .claude) == .sent)
        #expect(!service.isShowingOptions)
        #expect(host.automatic.map(\.brief) == [brief.brief])
    }

    @Test("an iterated brief is held for the sheet, and a repeat of it is a duplicate")
    func iteratedBriefShowsSheetThenDeduplicates() async throws {
        let host = FakeDispatchHost()
        let service = DispatchService(manager: try manager(), wording: DispatchWordingAssembly())
        service.host = host
        let main = session()
        let brief = try #require(await confirmed("who calls ProcessRunner", route: iterated))

        #expect(try service.dispatch(session: main, confirmed: brief, verb: .claude) == .sent)
        #expect(service.isShowingOptions)
        #expect(service.pending?.pending.brief == brief.brief)
        #expect(host.transfers.map(\.destination) == ["Background agent (pending confirmation)"])
        #expect(host.automatic.isEmpty)

        #expect(try service.dispatch(session: main, confirmed: brief, verb: .claude) == .alreadyInFlight)
        #expect(host.transfers.count == 1)
    }

    private let iterated = [VoiceTool.iterationsKey: "3"]

    @Test("with no app behind it the decision throws, as the closure did")
    func noHostThrows() async throws {
        let service = DispatchService(manager: try manager(), wording: DispatchWordingAssembly())
        let brief = try #require(await confirmed("who calls ProcessRunner"))
        #expect(throws: CancellationError.self) {
            try service.dispatch(session: session(), confirmed: brief, verb: .claude)
        }
    }

    /// A route this setup cannot dispatch to: the plan asks one question.
    private let unsupportedRoute = [VoiceTool.backgroundHarnessKey: "codex",
                                    VoiceTool.backgroundModelKey: "gpt-4-vega"]
    private let unsupportedQuestion = "I heard a model Bicycle cannot dispatch to on this setup. "
        + "Which supported model should I use?"

    @Test("a route question holds the brief, and a route-only answer completes the held brief on that route")
    func heldRouteQuestionCompletedByARouteOnlyAnswer() async throws {
        let host = FakeDispatchHost()
        let service = DispatchService(manager: try manager(), wording: DispatchWordingAssembly())
        service.host = host
        let main = session()
        let held = try #require(await confirmed("check the build", route: unsupportedRoute))
        let answer = try #require(await confirmed("use claude"))

        #expect(try service.dispatch(session: main, confirmed: held, verb: .claude) == .sent)
        let operationID = try #require(service.pending?.pending.operationID)
        #expect(service.heldRouteQuestion?.operationID == operationID)
        #expect(service.heldRouteQuestion?.sessionID == main.sessionID)
        #expect(host.calls == ["held=true", "speak"])
        #expect(host.spoken == [unsupportedQuestion])
        #expect(!service.isShowingOptions)

        #expect(try service.dispatch(session: main, confirmed: answer, verb: .claude) == .sent)
        #expect(host.completed.map(\.brief) == ["check the build"])
        #expect(host.completed.first?.operationID == operationID)
        #expect(host.completed.first?.route.harness == .claude)
        #expect(host.spoken == [unsupportedQuestion], "completing the held brief says nothing more here")
    }

    @Test("a different brief drops the held one aloud, on the held brief's lane, with the pending brief cleared")
    func heldRouteQuestionDroppedByADifferentBrief() async throws {
        let host = FakeDispatchHost()
        let service = DispatchService(manager: try manager(), wording: DispatchWordingAssembly())
        service.host = host
        let main = session()
        let held = try #require(await confirmed("check the build", route: unsupportedRoute))
        let other = try #require(await confirmed("summarise the README"))

        host.lineLane = .typed
        #expect(try service.dispatch(session: main, confirmed: held, verb: .claude) == .sent)
        host.lineLane = nil
        var pendingWhenDropped: String?? = .none
        host.onSpeak = { pendingWhenDropped = .some(service.pending?.pending.brief) }

        #expect(try service.dispatch(session: main, confirmed: other, verb: .claude) == .sent)

        #expect(host.spoken.last == "I've dropped the earlier request I was holding: check the build.")
        #expect(host.spokenLanes.last == .typed)
        #expect(pendingWhenDropped == .some(nil), "the held brief is cleared before the line is said")
        #expect(service.heldRouteQuestion == nil)
        #expect(host.heldChanges == [true, false])
        #expect(host.automatic.map(\.brief) == ["summarise the README"])
    }

    @Test("a spoken yes with the sheet up on this board presses Send with the sheet's choice, before any routing")
    func voiceYesSendsTheWaitingSheet() async throws {
        let host = FakeDispatchHost()
        let service = DispatchService(manager: try manager(), wording: DispatchWordingAssembly())
        service.host = host
        let main = session()
        let brief = try #require(await confirmed("who calls ProcessRunner", route: iterated))
        let yes = try #require(await confirmed("yes"))

        #expect(try service.dispatch(session: main, confirmed: brief, verb: .claude) == .sent)
        #expect(service.isShowingOptions)
        let heldID = try #require(service.pending?.pending.operationID)
        host.calls = []

        #expect(try service.dispatch(session: main, confirmed: yes, verb: .claude) == .sent)
        #expect(host.calls == ["speak", "confirm"])
        #expect(host.spoken.last == "Starting the agent.")
        #expect(host.confirmations.last?.choice == host.settings.dispatchDefaults(for: service.pendingVerb))
        #expect(host.confirmations.last?.operationID == heldID)
        #expect(host.transfers.count == 1, "routing never ran: no second transfer row")

        let chosen = DispatchChoice(model: "claude-haiku-5", effort: .low,
                                    permissionMode: host.settings.dispatchDefaults(for: .claude).permissionMode,
                                    codexSandbox: host.settings.dispatchDefaults(for: .claude).codexSandbox)
        service.selection = chosen
        #expect(try service.dispatch(session: main, confirmed: yes, verb: .claude) == .sent)
        #expect(host.confirmations.last?.choice == chosen)
        #expect(host.confirmations.last?.operationID == heldID)
    }
}
