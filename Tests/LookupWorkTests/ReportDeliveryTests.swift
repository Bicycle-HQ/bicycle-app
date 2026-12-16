import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Compose
@testable import Stage
@testable import Work
@testable import CanvasAssembly
@testable import TestSupport

// VOI-232 (Task 16b): AppModel+Reports moved to CanvasAssembly's
// `ReportDelivery`, and AppModel's restyle, island and whiteboard
// presenters to `VoiceTurnPresenter`. These pin what the app did before
// the move.

@MainActor
private final class FakeReportVoice: ReportVoice {
    var calls: [String] = []
    func announceLookup(_ run: WorkRun, answer: LookupAnswer) async {
        calls.append("lookup")
    }
    func announceLookupFailure(_ run: WorkRun, reason: String) async { calls.append("lookupFailure \(reason)") }
    func announceAuthoring(_ job: AuthoringCoordinator.Job, line: String?) async {
        calls.append("authoring line=\(line ?? "nil")")
    }
    func speakHeldLookupSummary(_ sentence: String, jobID: UUID?, boardID: UUID?) async { calls.append("heldSummary \(sentence)") }
    func announceAuthoringFailure(_ job: AuthoringCoordinator.Job, reason: String) async {
        calls.append("authoringFailure \(reason)")
    }
}

private final class EventLog: EventSink {
    private let box = Mutex<[Decide.Event]>([])
    var events: [Decide.Event] { box.withLock { $0 } }
    func receive(_ event: Decide.Event) { box.withLock { $0.append(event) } }
}

@MainActor
private final class FakeReportHost: EventSinkHost {
    let log = EventLog()
    var eventSink: any EventSink { log }
}

@MainActor
private final class QuietConsentVoice: ConsentVoice {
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

@MainActor
private final class Drawing: WhiteboardDrawing {
    let board: UUID?
    init(board: UUID?) { self.board = board }
    nonisolated func draw(_ request: PresentationRequest) async -> UUID? { await MainActor.run { board } }
}

@MainActor
private struct Fixture {
    let boardID = UUID()
    let registry = CanvasCoordinatorRegistry()
    let manager: SessionManager
    let reports = ReportStore()
    let delivery: ReportDelivery
    let voice = FakeReportVoice()
    let host = FakeReportHost()
    let authoring: AuthoringCoordinator
    let followUps: FollowUpDriver
    let outcomes: IslandOutcomeHandler

    init() throws {
        let coordinator = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "00000000-0000-4000-8000-00000000a001", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        registry.register(coordinator, for: boardID)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("report-delivery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        manager = SessionManager(boardStore: BoardStore(directory: dir),
                                 lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) }))
        let consents = ConsentWiring(manager: manager, consents: ConsentCoordinator(), voice: QuietConsentVoice())
        delivery = ReportDelivery(registry: registry, reportStore: reports, consents: consents)
        delivery.voice = voice
        delivery.host = host
        authoring = AuthoringCoordinator(
            registry: registry,
            credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: { _, _, _, _ in
                try? await Task.sleep(for: .seconds(5))
                return .failure(.http(status: 500, body: ""))
            })
        let islands = WorkingIslandDriver(registry: registry)
        followUps = FollowUpDriver(registry: registry, authoring: authoring, workingIslands: islands)
        outcomes = IslandOutcomeHandler(
            manager: manager, workingIslands: islands, registry: registry,
            previewHandoffs: PreviewHandoffDriver(registry: registry, supervisor: ServeSupervisor(launcher: FakeServeLauncher()), approvals: CommandApprovals(load: { [] }, save: { _ in })), followUps: followUps,
            reportStore: reports, loops: LoopNarrator(registry: registry), reports: delivery)
    }

    func run(lane: TurnLane) -> WorkRun {
        WorkRun(id: UUID(), brief: "why does it start cold?", cwd: "/repo", parentSessionID: nil, verb: .claude,
                scope: .board(id: boardID, sessionID: "00000000-0000-4000-8000-00000000a001"), startedAt: Date(), state: .running,
                finishedAt: Date(), lane: lane)
    }

    func job() -> AuthoringCoordinator.Job {
        AuthoringCoordinator.Job(id: UUID(), boardID: boardID, islandID: "i-1", title: "Cold start",
                                 parentIslandID: nil, startedAt: Date(), state: .running)
    }

    var notices: [String] {
        host.log.events.compactMap { if case let .report(report, _) = $0 { return report.notice } else { return nil } }
    }

    func session() throws -> AgentSession {
        let json = """
        [{"pid":123,"cwd":"/repo","kind":"interactive","sessionId":"00000000-0000-4000-8000-00000000a001","name":"scooter","status":"idle"}]
        """
        return try JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
    }
}

@MainActor
@Suite("ReportDelivery and VoiceTurnPresenter")
struct ReportDeliveryTests {

    // MARK: - ReportDelivery

    @Test("a spoken answer joins the history unspoken and goes to the decider with the line as its notice")
    func spokenAnswer() async throws {
        let f = try Fixture()
        let run = f.run(lane: .spoken)
        let report = f.delivery.agentReport(for: run, answer: LookupAnswer(spoken: "It loads first.", detail: "d"))
        #expect(f.reports.reports(board: f.boardID).count == 1, "the report is kept on its board")

        f.delivery.deliverLookupAnswer(run, answer: LookupAnswer(spoken: "It loads first.", detail: "d"),
                                       report: report, line: "It loads the model first.")

        #expect(f.notices == ["It loads the model first."])
        #expect(await waitUntil(3) { @MainActor in f.voice.calls == ["lookup"] })
    }

    @Test("a typed answer is written to its transcript and never reaches the decider")
    func typedAnswer() async throws {
        let f = try Fixture()
        let run = f.run(lane: .typed)
        f.delivery.deliverLookupAnswer(run, answer: LookupAnswer(spoken: "s", detail: "d"),
                                       report: Decide.Report(task: run.taskID, notice: "n"), line: "line")
        #expect(await waitUntil(3) { @MainActor in f.voice.calls == ["lookup"] })
        #expect(f.notices.isEmpty)
    }

    @Test("a spoken failure goes to the decider with the failure notice; a typed one to the transcript")
    func failures() async throws {
        let f = try Fixture()
        f.delivery.deliverLookupFailure(f.run(lane: .spoken), reason: "timed out")
        #expect(f.notices == [ReportBuilder.failureNotice(brief: "why does it start cold?", reason: "timed out")])
        f.delivery.deliverLookupFailure(f.run(lane: .typed), reason: "gone")
        #expect(await waitUntil(3) { @MainActor in f.voice.calls == ["lookupFailure gone"] })
        #expect(f.notices.count == 1)
    }

    @Test("a landed island with a held spoken report sends that report with the island's line")
    func landedWithHeldReport() async throws {
        let f = try Fixture()
        let job = f.job()
        f.reports.hold(Decide.Report(task: UUID(), notice: "held"), forJob: job.id, typed: false)

        f.delivery.deliverAuthoringLanded(job, line: "Here it is.")

        #expect(f.notices == ["Here it is."])
        #expect(f.reports.takeHeld(job: job.id) == nil)
        #expect(await waitUntil(3) { @MainActor in f.voice.calls == ["authoring line=nil"] })
    }

    @Test("a held typed summary goes to its transcript; a failure with nothing held goes to the decider")
    func heldSummaryAndFailure() async throws {
        let f = try Fixture()
        let typedJob = f.job()
        f.reports.hold(Decide.Report(task: nil, notice: "held"), forJob: typedJob.id, typed: true)
        f.delivery.deliverHeldSummary("The summary.", job: typedJob)
        #expect(await waitUntil(3) { @MainActor in f.voice.calls == ["heldSummary The summary."] })

        let job = f.job()
        f.delivery.deliverAuthoringFailure(job, reason: "refused")
        #expect(f.notices == [ReportBuilder.authoringFailureNotice(title: "Cold start", reason: "refused")])
    }

    // MARK: - VoiceTurnPresenter

    @Test("island presentation with no board fails the visual")
    func noBoard() throws {
        let f = try Fixture()
        let presenter = VoiceTurnPresenter(
            manager: f.manager, followUps: f.followUps, authoring: f.authoring, outcomes: f.outcomes,
            boardContext: BoardContextProvider(registry: f.registry), registry: f.registry,
            whiteboard: Drawing(board: nil))
        let session = try f.session()

        let visual = PendingVisual()
        let request = PresentationRequest(place: .island, question: "q", spokenGist: "g", visual: visual)
        presenter.presentIsland(session: session, request: request, turns: [])
        #expect(visual.state != .pending)
    }

    @Test("a voice-turn island on the board starts an authoring job, held as voice-answered, with its visual pending")
    func islandOnBoard() async throws {
        let f = try Fixture()
        _ = f.manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        let presenter = VoiceTurnPresenter(
            manager: f.manager, followUps: f.followUps, authoring: f.authoring, outcomes: f.outcomes,
            boardContext: BoardContextProvider(registry: f.registry), registry: f.registry,
            whiteboard: Drawing(board: nil))
        let session = try f.session()
        let boardID = try #require(f.manager.boards.first?.id)
        let board = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "00000000-0000-4000-8000-00000000a001", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        f.registry.register(board, for: boardID)
        let visual = PendingVisual()
        let request = PresentationRequest(place: .island, question: "why cold?", spokenGist: "It loads first.",
                                          visual: visual)

        presenter.presentIsland(session: session, request: request, turns: [])

        #expect(await waitUntil(3) { @MainActor in !f.outcomes.pendingVisuals.isEmpty })
        #expect(f.outcomes.pendingVisuals.values.first === visual)
        #expect(f.authoring.jobs.map(\.boardID) == [boardID])
        withExtendedLifetime(board) {}
    }

    @Test("a whiteboard request the collaboration model drew nothing for falls back to an island")
    func whiteboardFallsBack() async throws {
        let f = try Fixture()
        _ = f.manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        let boardID = try #require(f.manager.boards.first?.id)
        let board = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "00000000-0000-4000-8000-00000000a001", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        f.registry.register(board, for: boardID)
        let presenter = VoiceTurnPresenter(
            manager: f.manager, followUps: f.followUps, authoring: f.authoring, outcomes: f.outcomes,
            boardContext: BoardContextProvider(registry: f.registry), registry: f.registry,
            whiteboard: Drawing(board: nil))
        let visual = PendingVisual()
        let request = PresentationRequest(place: .whiteboardCollaborate, question: "draw the flow",
                                          spokenGist: "Here is the flow.", visual: visual)

        presenter.presentWhiteboard(session: try f.session(), request: request, turns: [])

        #expect(await waitUntil(3) { @MainActor in !f.outcomes.pendingVisuals.isEmpty })
        withExtendedLifetime(board) {}
    }
}
