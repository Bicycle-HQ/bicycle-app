import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work
@testable import TestSupport

// VOI-232 (Task 16b): AppModel's launch path (confirm, the automatic route,
// the start, the cancel, the held route question), its stop/reroute/route
// question/recall controls moved into Work as `DispatchLauncher` and
// `BackgroundTaskControl`. These pin what the app did before the move.

@MainActor
private final class FakeLaunchHost: DispatchLaunchHost {
    var settings = VoiceTuningSettings(firstChunkCharacters: 40)
    var lineLane: TurnLane?
    var spoken: [String] = []
    var laneAtSpeak: [TurnLane?] = []
    var transfers: [(lane: DebugLineLane, source: String)] = []
    var routed: (choice: DispatchChoice, source: String)?
    var resolvedBriefs: [String] = []

    func speakAside(for session: AgentSession?, lane: TurnLane?, as kind: SpeechKind, _ line: String) {
        spoken.append(line)
        laneAtSpeak.append(lineLane)
    }
    func recordTransfer(lane: DebugLineLane, source: String, destination: String, fields: [(String, String)]) {
        transfers.append((lane, source))
    }
    func preferredBackgroundModel(for familyID: String) -> String { familyID }
    func resolveBackgroundRoute(brief: String, verb: LookupVerb, fallback: DispatchChoice,
                                request: BackgroundRouteRequest, cwd: String) async
        -> (choice: DispatchChoice, source: String) {
        resolvedBriefs.append(brief)
        return routed ?? (fallback, "saved defaults")
    }
}

@MainActor
private struct Fixture {
    let manager: SessionManager
    let service: DispatchService
    let launcher: DispatchLauncher
    let control: BackgroundTaskControl
    let host = FakeLaunchHost()
    let session: AgentSession

    /// `runSeconds`: how long each run stays open before it ends.
    init(runSeconds: Double = 0) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dispatch-launcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lookups = LookupCoordinator(runner: { _, _, _, _, _, _ in
            if runSeconds > 0 { Thread.sleep(forTimeInterval: runSeconds) }
            return .failure(.cancelled)
        })
        manager = SessionManager(boardStore: BoardStore(directory: dir), lookups: lookups)
        service = DispatchService(manager: manager, wording: NoWording())
        launcher = DispatchLauncher(manager: manager, service: service)
        control = BackgroundTaskControl(manager: manager, service: service, launcher: launcher)
        launcher.host = host
        // Unknown facts never block, so these tests do not depend on this Mac's CLIs.
        service.launchFacts = { _ in RouteLaunchCheck.Facts() }
        control.host = host
        let json = """
        [{"pid":123,"cwd":"/repo","kind":"interactive","sessionId":"00000000-0000-4000-8000-00000000a001","name":"scooter","status":"idle"}]
        """
        session = try JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
        // A run needs a board to belong to.
        _ = manager.createBoard(name: "b", cwd: "/repo", target: .headless(
            agent: .claude, sessionID: UUID(uuidString: session.sessionID)!))
    }
}

@MainActor
private struct NoWording: DispatchWording {
    func taskEventLine(for outcome: TaskEventOutcome, proposal: TaskProposal?, words: String) -> String? { nil }
    var backgroundWorkNotice: String { "" }
    func heldRouteAnswer(brief: String, spokenRoute: BackgroundRoutePreference?) -> BackgroundRoutePreference? { nil }
}

@MainActor
@Suite("DispatchLauncher, BackgroundTaskControl")
struct DispatchLauncherTests {

    // MARK: - DispatchLauncher

    @Test("the sheet's Send starts the run with the choice, on the brief's lane, records it and says the route")
    func confirmStartsTheRun() throws {
        let f = try Fixture()
        f.manager.brief = "check the build"
        let pending = PendingDispatchBrief(typed: "check the build")
        f.service.pending = (f.session, pending, .claude)
        f.service.isShowingOptions = true
        let choice = f.host.settings.dispatchDefaults(for: .claude)

        f.launcher.confirmLookupDispatch(choice: choice)

        #expect(f.service.pending == nil)
        #expect(!f.service.isShowingOptions)
        #expect(f.manager.brief == "", "a typed brief leaves the box once it is sent")
        #expect(f.manager.lookups.runs.map(\.brief) == ["check the build"])
        #expect(f.host.transfers.map(\.source) == ["Dispatch options (manual)"])
        #expect(f.host.spoken == [DispatchLauncher.dispatchAnnouncement(verb: .claude, choice: choice)])
        #expect(f.host.laneAtSpeak == [pending.lane], "the line is said on the brief's lane")
        #expect(f.host.lineLane == nil, "and the lane is put back")
    }

    @Test("a stale confirmation is ignored and the sheet's brief stays pending")
    func staleConfirmationIgnored() throws {
        let f = try Fixture()
        f.service.pending = (f.session, PendingDispatchBrief(typed: "check the build"), .claude)

        f.launcher.confirmLookupDispatch(choice: f.host.settings.dispatchDefaults(for: .claude), operationID: UUID())

        #expect(f.service.pending != nil)
        #expect(f.manager.lookups.runs.isEmpty)
        #expect(f.host.spoken.isEmpty)
    }

    @Test("the automatic route starts the run with the resolved choice and clears the pending brief")
    func automaticRouteStartsTheRun() async throws {
        let f = try Fixture()
        f.host.settings = VoiceTuningSettings(firstChunkCharacters: 40, backgroundModelRoutingMode: .automatic)
        var chosen = f.host.settings.dispatchDefaults(for: .claude)
        chosen.effort = .high
        f.host.routed = (chosen, "jev")
        let pending = PendingDispatchBrief(typed: "check the build")
        f.service.pending = (f.session, pending, .claude)

        f.launcher.resolveLookupDispatch(
            session: f.session, pending: pending, verb: .claude,
            fallback: f.host.settings.dispatchDefaults(for: .claude),
            pendingOperationID: pending.operationID)

        #expect(await waitUntil(3) { @MainActor in !f.manager.lookups.runs.isEmpty })
        #expect(f.host.resolvedBriefs == ["check the build"])
        #expect(f.service.pending == nil)
        #expect(f.host.transfers.map(\.source) == ["Dispatch options (jev)"])
        #expect(f.host.spoken == [DispatchLauncher.dispatchAnnouncement(verb: .claude, choice: chosen)])
    }

    @Test("in Manual mode the run uses the saved choice and the router is never asked")
    func manualUsesTheSavedChoice() async throws {
        let f = try Fixture()
        let saved = f.host.settings.dispatchDefaults(for: .claude)

        f.launcher.resolveLookupDispatch(session: f.session, pending: PendingDispatchBrief(typed: "check the build"),
                                         verb: .claude, fallback: saved)

        #expect(await waitUntil(3) { @MainActor in !f.manager.lookups.runs.isEmpty })
        #expect(f.host.resolvedBriefs.isEmpty)
        #expect(f.host.transfers.map(\.source) == ["Dispatch options (saved defaults)"])
    }

    @Test("the sheet's Cancel records the cancel and closes the sheet")
    func cancelClosesTheSheet() throws {
        let f = try Fixture()
        f.service.pending = (f.session, PendingDispatchBrief(typed: "check the build"), .claude)
        f.service.isShowingOptions = true

        f.launcher.cancelLookupDispatch()

        #expect(f.host.transfers.map(\.lane) == [.cancelled])
        #expect(f.host.transfers.map(\.source) == ["Dispatch options"])
        #expect(f.service.pending == nil)
        #expect(!f.service.isShowingOptions)
    }

    @Test("a route named for a held brief clears the hold and sends that brief on the named harness")
    func heldBriefCompletedByARoute() async throws {
        let f = try Fixture()
        let pending = PendingDispatchBrief(typed: "check the build")
        f.service.pending = (f.session, pending, .claude)
        f.service.heldRouteQuestion = (f.session.sessionID, pending.operationID)

        f.launcher.completeHeldDispatch(session: f.session, pending: pending,
                                        route: BackgroundRoutePreference(harness: .codex))

        #expect(f.service.heldRouteQuestion == nil)
        #expect(await waitUntil(3) { @MainActor in !f.manager.lookups.runs.isEmpty })
        #expect(f.manager.lookups.runs.map(\.verb) == [.codex])
        #expect(f.service.pending == nil)
    }

    @Test("a reroute starts the replacement, cancels the running original and keeps where it went")
    func rerouteReplacesTheRunningRun() async throws {
        let f = try Fixture(runSeconds: 3)
        let old = f.manager.lookUp("check the build", verb: .claude, from: f.session)
        let choice = f.host.settings.dispatchDefaults(for: .codex)
        var pending = PendingDispatchBrief(rerouting: old)
        pending.lane = old.lane

        f.launcher.startLookupDispatch(session: f.session, pending: pending, verb: .codex, choice: choice,
                                       source: "spoken model", moving: true, replacingRun: old)

        #expect(f.manager.lookups.runs.count == 2)
        #expect(f.manager.lookups.runs.first { $0.id == old.id }?.state == .cancelled)
        #expect(f.launcher.takeReroutedDestination(old.id) == "Codex " + choice.model)
        #expect(f.launcher.takeReroutedDestination(old.id) == nil)
        #expect(f.host.spoken == [DispatchLauncher.dispatchAnnouncement(verb: .codex, choice: choice, moving: true)])
    }

    // MARK: - BackgroundTaskControl

    @Test("2026-12-06 repro: codex gpt-6-sol on a ChatGPT account that does not list it is refused at launch")
    func unlaunchableRouteDoesNotSpawn() throws {
        let f = try Fixture()
        f.service.launchFacts = { verb in
            verb == .codex
                ? .init(installed: true, signedIn: true, models: ["gpt-5.5", "gpt-5.4-mini"], account: "chatgpt")
                : .init()
        }
        let pending = PendingDispatchBrief(typed: "fix the tests")
        var choice = f.host.settings.dispatchDefaults(for: .codex)
        choice.model = "gpt-6-sol"

        f.launcher.startLookupDispatch(session: f.session, pending: pending, verb: .codex, choice: choice,
                                       source: "spoken route")

        #expect(f.manager.lookups.runs.isEmpty, "nothing spawns, and no model is dropped")
        #expect(f.host.spoken == ["Codex can't run gpt-6-sol on your ChatGPT account."])
        #expect(f.service.heldRouteQuestion == nil, "the launch backstop refuses; it never asks or holds")
    }

    @Test("a stop with nothing running says so")
    func stopWithNothingRunning() throws {
        let f = try Fixture()
        f.control.cancelBackgroundTask(named: "the build", in: f.session)
        #expect(f.host.spoken == ["There isn't a background task running here."])
    }

    @Test("stop everything, on a quiet turn, stops every running task and says how many")
    func stopEverything() throws {
        let f = try Fixture(runSeconds: 3)
        _ = f.manager.lookUp("check the build", verb: .claude, from: f.session)
        _ = f.manager.lookUp("read the logs", verb: .claude, from: f.session)

        f.control.cancelBackgroundTask(named: "everything", in: f.session, quietTurn: true)

        #expect(f.host.spoken == ["Stopped all 2 background tasks."])
    }

    @Test("a reroute with no task, and one that names no route, ask instead of acting")
    func rerouteAsks() throws {
        let f = try Fixture()
        f.control.rerouteBackgroundTask(task: nil, to: BackgroundRoutePreference(), in: f.session)
        f.control.rerouteBackgroundTask(task: nil, to: BackgroundRoutePreference(harness: .codex), in: f.session)
        #expect(f.host.spoken == [
            "I didn't catch which agent or model to move that to. Which should I use?",
            "There isn't a background task here to send elsewhere."
        ])
        #expect(f.manager.lookups.runs.isEmpty)
    }

    @Test("a recall goes to the board's agent on the line's lane, and its quiet cancel is taken once")
    func recallAndQuietCancel() throws {
        let f = try Fixture(runSeconds: 3)
        f.host.lineLane = .typed

        let runID = try #require(f.control.recall("what does the cache hold?", from: f.session))

        let run = try #require(f.manager.lookups.runs.first { $0.id == runID })
        #expect(run.brief == "what does the cache hold?")
        #expect(run.lane == .typed)
        #expect(f.control.cancelRecall(runID))
        #expect(f.control.takeQuietCancel(runID))
        #expect(!f.control.takeQuietCancel(runID))
        #expect(!f.control.cancelRecall(UUID()))
    }
}
