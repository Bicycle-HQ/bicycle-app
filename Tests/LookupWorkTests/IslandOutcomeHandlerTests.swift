import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Stage
@testable import Work
@testable import CanvasAssembly
@testable import TestSupport

// VOI-232: AppModel's run-event and island-outcome bodies moved into
// `IslandOutcomeHandler`. These pin what the app did with a failed island
// and a cancelled run before the move.

@MainActor
private final class FakeOutcomeHost: IslandOutcomeHost, NarratedLoops, IslandReports {
    var narratingLoop: (boardID: UUID, islandID: String, statementID: String, generation: UInt64, document: String?)?
    var quiet: Set<UUID> = []
    var rerouted: [UUID: String] = [:]
    var cancelledAnnounced: [(run: UUID, reroutedTo: String?)] = []
    var authoringFailures: [(job: UUID, reason: String)] = []
    var calls: [String] = []
    var notedJobs: [UUID] = []
    var lookupLines: [String?] = []
    var reportedAnswers: [LookupAnswer] = []
    var landedLines: [String?] = []
    var heldSummaries: [String] = []
    var loopHolds: [(reason: LoopIsland.HoldReason, islandID: String?, generation: UInt64?)] = []
    /// Run at `noteJob`, so a test can read the report store at that moment.
    var onNoteJob: ((UUID) -> Void)?

    func recordTransfer(lane: DebugLineLane, source: String, destination: String, fields: [(String, String)]) {
        calls.append("transfer")
    }
    func agentReport(for run: WorkRun, answer: LookupAnswer) -> Decide.Report {
        calls.append("agentReport")
        reportedAnswers.append(answer)
        return Decide.Report(task: run.taskID, notice: "Report: " + answer.spoken)
    }
    func noteJob(_ jobID: UUID, startedBy run: WorkRun) {
        calls.append("noteJob")
        notedJobs.append(jobID)
        onNoteJob?(jobID)
    }
    func deliverLookupAnswer(_ run: WorkRun, answer: LookupAnswer, report: Decide.Report, line: String?) {
        calls.append("deliverLookupAnswer")
        lookupLines.append(line)
    }
    func deliverLookupFailure(_ run: WorkRun, reason: String) { calls.append("deliverLookupFailure") }
    func takeQuietCancel(_ runID: UUID) -> Bool { quiet.remove(runID) != nil }
    func takeReroutedDestination(_ runID: UUID) -> String? { rerouted.removeValue(forKey: runID) }
    func announceLookupCancelled(_ run: WorkRun, reroutedTo: String?) async {
        cancelledAnnounced.append((run.id, reroutedTo))
    }
    func holdNarratedLoop(reason: LoopIsland.HoldReason, islandID: String?, statementID: String?,
                          generation: UInt64?) async {
        loopHolds.append((reason, islandID, generation))
    }
    func deliverAuthoringLanded(_ job: AuthoringCoordinator.Job, line: String?) {
        calls.append("landed")
        landedLines.append(line)
    }
    func deliverHeldSummary(_ sentence: String, job: AuthoringCoordinator.Job) {
        calls.append("heldSummary")
        heldSummaries.append(sentence)
    }
    func deliverAuthoringFailure(_ job: AuthoringCoordinator.Job, reason: String) {
        authoringFailures.append((job.id, reason))
    }
}

@MainActor
private struct Fixture {
    let boardID = UUID()
    let registry = CanvasCoordinatorRegistry()
    let board: BoardCanvasCoordinator
    let authoring: AuthoringCoordinator
    let handler: IslandOutcomeHandler
    let host = FakeOutcomeHost()
    let reports = ReportStore()
    let launcher = FakeServeLauncher()
    let manager: SessionManager

    init(runner: @escaping AuthoringCoordinator.Runner) throws {
        board = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "sess-1", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        registry.register(board, for: boardID)
        authoring = AuthoringCoordinator(
            registry: registry,
            credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: runner)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("outcome-handler-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        manager = SessionManager(boardStore: BoardStore(directory: dir),
                                     lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) }))
        let islands = WorkingIslandDriver(registry: registry)
        handler = IslandOutcomeHandler(
            manager: manager, workingIslands: islands, registry: registry,
            previewHandoffs: PreviewHandoffDriver(
                registry: registry, supervisor: ServeSupervisor(launcher: launcher, probe: { _, _ in true }),
                approvals: CommandApprovals(load: { [] }, save: { _ in })),
            followUps: FollowUpDriver(registry: registry, authoring: authoring, workingIslands: islands),
            reportStore: reports, loops: host, reports: host)
        handler.host = host
    }
}

private func run(boardID: UUID) -> WorkRun {
    WorkRun(id: UUID(), brief: "check the build", cwd: "/repo", parentSessionID: nil, verb: .claude,
            scope: .board(id: boardID, sessionID: "sess-1"), startedAt: Date(), state: .cancelled, finishedAt: Date())
}

private func answeredRun(scope: ConversationScope, lane: TurnLane = .spoken) -> WorkRun {
    WorkRun(id: UUID(), brief: "why does it start cold?", cwd: "/repo", parentSessionID: nil, verb: .claude,
            scope: scope, startedAt: Date(), state: .running, finishedAt: Date(), lane: lane)
}

private func job(boardID: UUID, islandID: String) -> AuthoringCoordinator.Job {
    AuthoringCoordinator.Job(id: UUID(), boardID: boardID, islandID: islandID, title: "T",
                             parentIslandID: nil, startedAt: Date(), state: .running)
}

private let loopDocument = "lp = Loop(\"A\", [fl], [f1])"

@Suite("IslandOutcomeHandler")
struct IslandOutcomeHandlerTests {

    @Test("a recipe uses shared permission consent and voice allow starts its preview once")
    @MainActor
    func previewConsentRunsOnRun() async throws {
        let fixture = try Fixture(runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("consent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let answer = LookupAnswer(spoken: "s", detail: "d",
                                  recipe: ServeRecipe(kind: .devServer, command: "pnpm dev", title: "Landing"))
        let run = WorkRun(id: UUID(), brief: "open the site", cwd: root.path, parentSessionID: nil, verb: .claude,
                          scope: .board(id: fixture.boardID, sessionID: "sess-1"), startedAt: Date(),
                          state: .answered(answer), finishedAt: Date())
        fixture.handler.runEvent(.answered(run, answer))
        fixture.handler.runEvent(.answered(run, answer)) // Re-delivery must not duplicate the permission.
        for _ in 0..<1000 where fixture.manager.permissions.pending.isEmpty { await Task.yield() }
        let asked = try #require(fixture.manager.permissions.pending.first)
        #expect(fixture.manager.permissions.pending.count == 1)
        #expect(asked.source.token == run.id.uuidString.lowercased())
        #expect(asked.source.cwd == root.resolvingSymlinksInPath().path)
        #expect(asked.request.toolName == "Bash")
        #expect(asked.request.description == "pnpm dev")
        #expect(fixture.launcher.launches.isEmpty)
        #expect(fixture.host.reportedAnswers.contains { $0.spoken.contains("not started") })
        fixture.manager.permissions.answer(requestID: asked.id, decision: .allow, via: "voice")
        for _ in 0..<1000 where fixture.launcher.launches.isEmpty { await Task.yield() }
        #expect(fixture.launcher.launches.count == 1)
        #expect(fixture.board.preview(forTaskID: run.id.uuidString.lowercased()) != nil)
        fixture.manager.permissions.answer(requestID: asked.id, decision: .allow, via: "duplicate")
        #expect(fixture.launcher.launches.count == 1)
        #expect(fixture.manager.permissions.pending.isEmpty)
    }

    @Test("Not now starts nothing")
    @MainActor
    func previewConsentNotNow() async throws {
        let fixture = try Fixture(runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let answer = LookupAnswer(spoken: "s", detail: "d",
                                  recipe: ServeRecipe(kind: .devServer, command: "pnpm dev", title: "Landing"))
        let run = WorkRun(id: UUID(), brief: "open the site", cwd: "/repo", parentSessionID: nil, verb: .claude,
                          scope: .board(id: fixture.boardID, sessionID: "sess-1"), startedAt: Date(),
                          state: .answered(answer), finishedAt: Date())
        fixture.handler.runEvent(.answered(run, answer))
        for _ in 0..<1000 where fixture.manager.permissions.pending.isEmpty { await Task.yield() }
        let asked = try #require(fixture.manager.permissions.pending.first)
        fixture.manager.permissions.answer(requestID: asked.id, decision: .deny(reason: "not now"), via: "voice")
        for _ in 0..<100 { await Task.yield() }
        #expect(fixture.launcher.launches.isEmpty)
        #expect(fixture.board.preview(forTaskID: run.id.uuidString.lowercased()) == nil)
        #expect(fixture.manager.permissions.pending.isEmpty)
    }

    @Test("a failed island fails its turn's pending visual and is delivered as a failure")
    @MainActor
    func failedIslandFailsPendingVisual() async throws {
        let fixture = try Fixture(runner: { _, _, _, onChunk in
            onChunk("root = ")
            await Task.yield()
            return .failure(.http(status: 429, body: "slow down"))
        })
        fixture.authoring.addObserver(fixture.handler)
        let job = try #require(fixture.authoring.author(
            boardID: fixture.boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "Doomed", parentIslandID: nil, anchor: nil))
        let visual = PendingVisual()
        fixture.handler.pendingVisuals[job.islandID] = visual

        await fixture.authoring.wait(for: job.id)

        #expect(visual.state == .failed("island failed"))
        #expect(fixture.handler.pendingVisuals[job.islandID] == nil)
        #expect(fixture.host.authoringFailures.map(\.job) == [job.id])
        withExtendedLifetime(fixture.board) {}
    }

    @Test("a cancelled run is announced with where it was moved, and a quietly cancelled one is not")
    @MainActor
    func cancelledRunAnnouncement() async throws {
        let fixture = try Fixture(runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let moved = run(boardID: fixture.boardID)
        let quiet = run(boardID: fixture.boardID)
        fixture.host.rerouted[moved.id] = "Codex gpt-5"
        fixture.host.quiet = [quiet.id]

        fixture.handler.runEvent(.cancelled(quiet))
        fixture.handler.runEvent(.cancelled(moved))
        for _ in 0..<150 where fixture.host.cancelledAnnounced.isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(fixture.host.cancelledAnnounced.map(\.run) == [moved.id])
        #expect(fixture.host.cancelledAnnounced.first?.reroutedTo == "Codex gpt-5")
        #expect(fixture.host.quiet.isEmpty)
        #expect(fixture.host.rerouted.isEmpty)
        withExtendedLifetime(fixture.board) {}
    }

    @Test("an answered look-up that starts a document: transfer, report, noteJob, held report, then no line")
    @MainActor
    func answeredLookupWithAJob() async throws {
        // The handler is not the author's observer here, so the job's end
        // reaches nothing this test reads.
        let fixture = try Fixture(runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let answered = answeredRun(scope: .board(id: fixture.boardID, sessionID: "sess-1"), lane: .typed)
        var heldAtNoteJob: ReportStore.Held?
        fixture.host.onNoteJob = { heldAtNoteJob = fixture.reports.takeHeld(job: $0) }

        fixture.handler.runEvent(.answered(answered, LookupAnswer(spoken: "It loads the model.", detail: "d")))

        #expect(fixture.host.calls == ["transfer", "agentReport", "noteJob", "deliverLookupAnswer"])
        let jobID = try #require(fixture.host.notedJobs.first)
        #expect(fixture.authoring.jobs.map(\.id) == [jobID])
        #expect(heldAtNoteJob == nil, "the report is held after noteJob, not before")
        let held = try #require(fixture.reports.takeHeld(job: jobID))
        #expect(held.report.notice == "Report: It loads the model.")
        #expect(held.typed)
        #expect(fixture.host.lookupLines == [nil], "the summary waits for the document")
        withExtendedLifetime(fixture.board) {}
    }

    @Test("an answered look-up with no document coming says the report's notice")
    @MainActor
    func answeredLookupWithNoJob() async throws {
        let fixture = try Fixture(runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let answered = answeredRun(scope: .session(id: "sess-1"))

        fixture.handler.runEvent(.answered(answered, LookupAnswer(spoken: "It loads the model.", detail: "d")))

        #expect(fixture.host.calls == ["transfer", "agentReport", "deliverLookupAnswer"])
        #expect(fixture.host.notedJobs.isEmpty)
        #expect(fixture.host.lookupLines == ["Report: It loads the model."])
        withExtendedLifetime(fixture.board) {}
    }

    @Test("a landed loop island says nothing, and holds the loop narrating on that island")
    @MainActor
    func landedLoopIsSilentAndHoldsNarration() async throws {
        let fixture = try Fixture(runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let landed = job(boardID: fixture.boardID, islandID: "isl-1")
        fixture.host.narratingLoop = (fixture.boardID, "isl-1", "lp", 7, nil)

        fixture.handler.islandOutcome(.landed(IslandLanding(
            job: landed, outcome: AuthoringRunner.Outcome(text: loopDocument, spoken: "Here it is.", stopReason: nil))))
        for _ in 0..<150 where fixture.host.loopHolds.isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(fixture.host.landedLines == [nil])
        #expect(fixture.host.loopHolds.map(\.reason) == [.replaced])
        #expect(fixture.host.loopHolds.first?.islandID == "isl-1")
        #expect(fixture.host.loopHolds.first?.generation == 7)
        withExtendedLifetime(fixture.board) {}
    }

    @Test("a landed ordinary island says its own line")
    @MainActor
    func landedOrdinaryIslandSaysItsLine() async throws {
        let fixture = try Fixture(runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let landed = job(boardID: fixture.boardID, islandID: "isl-2")

        fixture.handler.islandOutcome(.landed(IslandLanding(
            job: landed, outcome: AuthoringRunner.Outcome(text: "root = Prose(\"x\")", spoken: "Here it is.",
                                                          stopReason: nil))))

        #expect(fixture.host.landedLines == ["Here it is."])
        #expect(fixture.host.loopHolds.isEmpty)
        withExtendedLifetime(fixture.board) {}
    }

    @Test("a summary held for a document that then fails is said as the held summary")
    @MainActor
    func heldSummaryReleasedWhenTheDocumentFails() async throws {
        let fixture = try Fixture(runner: { _, _, _, _ in
            await Task.yield()
            return .failure(.http(status: 429, body: "slow down"))
        })
        fixture.authoring.addObserver(fixture.handler)
        let answered = answeredRun(scope: .board(id: fixture.boardID, sessionID: "sess-1"))

        fixture.handler.runEvent(.answered(answered, LookupAnswer(spoken: "It loads the model.", detail: "d")))
        let jobID = try #require(fixture.host.notedJobs.first)
        await fixture.authoring.wait(for: jobID)

        #expect(fixture.host.lookupLines == [nil])
        #expect(fixture.host.heldSummaries == ["Report: It loads the model. " + AnswerAnnouncement.couldNotWriteUp])
        #expect(fixture.host.authoringFailures.isEmpty)
        withExtendedLifetime(fixture.board) {}
    }
}
