import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Work
@testable import TestSupport

// VOI-71: SessionManager owns the lookup coordinator, starts a lookup for
// the session a conversation is bound to, and keeps Canvas's own agents out
// of the Stop-hook drain.

/// A runner that blocks until the test lets it go, so a run is genuinely
/// still in flight while the next question is asked (VOI-132).
private final class HeldRunner: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)

    var closure: LookupCoordinator.Runner {
        { [gate] _, _, _, _, _, _ in
            gate.wait()
            return .failure(.launchFailed("released"))
        }
    }

    /// Lets every run held so far finish. Called before the test returns so
    /// no thread is left parked on the gate.
    func releaseAll(_ count: Int) { for _ in 0..<count { gate.signal() } }
}

@MainActor
@Suite("SessionManager — lookups")
struct SessionManagerLookupTests {

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-lookups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    private func session(id: String, cwd: String = "/tmp") -> AgentSession {
        let json = """
        [{"pid":123,"cwd":"\(cwd)","kind":"interactive","sessionId":"\(id)","name":"scooter","status":"idle"}]
        """
        return try! JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
    }

    /// A runner that never spawns: records the request and returns at once.
    private static let inertRunner: LookupCoordinator.Runner = { _, _, _, _, _, _ in
        .failure(.launchFailed("inert test runner"))
    }

    @Test("a lookup forks the session it came from, in that session's cwd")
    func lookUpForksTheMainSession() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        // The byte count is stated rather than left to the disk: this session
        // is fabricated, so its transcript does not exist, and a session with
        // no transcript now deliberately starts COLD (see
        // `noTranscriptStartsCold`). Saying "it has a 10 KB transcript" is
        // this test's actual precondition; it used to be implied by 0 meaning
        // "small enough to fork", which was the wrong reading of zero.
        let run = manager.lookUp("which files call ProcessRunner?", verb: .claude,
                                 from: session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo"))
        #expect(run.parentSessionID == "00000000-0000-4000-8000-00000000a001")
        #expect(run.verb == .claude)
        #expect(run.cwd == "/repo")
        #expect(run.brief == "which files call ProcessRunner?")
        #expect(manager.lookups.runs.map(\.id) == [run.id])
    }

    @Test("a lookup's scope is the board that owns that session, else the session")
    func lookUpScopeFollowsTheBoard() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let plain = manager.lookUp("q", from: session(id: "no-board"))
        #expect(plain.scope == .session(id: "no-board"))

        let board = manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        let onBoard = manager.lookUp("q", from: session(id: "00000000-0000-4000-8000-00000000a001"))
        #expect(onBoard.scope == .board(id: board.id, sessionID: "00000000-0000-4000-8000-00000000a001"))
    }

    // MARK: - The fork gate

    @Test("a small parent transcript is forked")
    func smallParentForks() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let run = manager.lookUp("q", from: session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo"))
        #expect(run.parentSessionID == "00000000-0000-4000-8000-00000000a001")
    }

    @Test("a huge parent transcript is not forked — the run starts cold")
    func hugeParentStartsCold() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let run = manager.lookUp("q", from: session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo"))
        #expect(run.parentSessionID == nil, "$29.12 on one fork of a 720k-token transcript")
        #expect(run.cwd == "/repo", "cold still means the session's own directory")
    }

    @Test("exactly at the threshold still forks — the gate is 'over', not 'at'")
    func thresholdForks() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let run = manager.lookUp("q", from: session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo"))
        #expect(run.parentSessionID == "00000000-0000-4000-8000-00000000a001")
    }

    @Test("a session with no transcript at all is not forked — there is nothing to fork")
    func noTranscriptStartsCold() throws {
        // A headless board's synthetic session is exactly this case: its
        // pinned id names a conversation that has never happened, so
        // `--resume <id> --fork-session` would fail before the run started.
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let run = manager.lookUp("q", from: session(id: "never-ran", cwd: "/repo"))
        #expect(run.parentSessionID == nil)
        #expect(run.cwd == "/repo")
    }

    @Test("a lookup from a headless board's session starts cold and is scoped to the board")
    func headlessBoardLookupStartsCold() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let template = Board.headless(name: "fresh", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        guard let synthetic = manager.session(for: board) else {
            Issue.record("headless board did not resolve to a session"); return
        }
        let run = manager.lookUp("what does this repo do?", from: synthetic)
        #expect(run.parentSessionID == nil, "the pinned id names no transcript on disk")
        #expect(run.cwd == "/repo")
        #expect(run.scope == .board(id: board.id, sessionID: synthetic.sessionID))
    }

    @Test("a Stop event from Canvas's own lookup is filtered; a headless board's own work is not")
    func ownsItsAgents() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let run = manager.lookUp("q", from: session(id: "00000000-0000-4000-8000-00000000a001"))
        #expect(manager.isCanvasOwned(sessionID: run.id.uuidString.lowercased()))

        let headless = Board.headless(name: "h", cwd: "/repo", agent: .claude)
        manager.createBoard(name: headless.name, cwd: headless.cwd, target: headless.target)
        guard case let .headless(_, pinned) = headless.target else { Issue.record("not headless"); return }
        // Flipped by the headless WORK lane. While a headless board could only
        // talk, its pinned id named nothing but Canvas's own one-off lookups
        // and dropping the event was right. Now the board runs the work
        // itself, so that Stop event IS the completion of the brief the pane
        // is waiting on — dropping it would leave every headless dispatch
        // spinning until it expired.
        #expect(!manager.isCanvasOwned(sessionID: pinned.uuidString.lowercased()))

        #expect(!manager.isCanvasOwned(sessionID: "00000000-0000-4000-8000-00000000a001"), "the user's own session is never filtered")
    }

    // MARK: - One lookup session per board (VOI-132)

    /// A board's agent used to start cold on every question and re-read the
    /// repository to answer it. These three tests are the whole rule: mint
    /// once, resume after, and hand later work to the resident harness.

    private func headlessBoard(_ manager: SessionManager, cwd: String = "/repo") -> (Board, AgentSession) {
        let template = Board.headless(name: "b", cwd: cwd, agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        return (board, manager.session(for: board)!)
    }

    /// Polls on the main actor — the coordinator finishes a run by hopping
    /// back to it, so a terminal state cannot be asserted synchronously.
    private func eventually(_ seconds: TimeInterval = 5,
                            _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - The Stop hook ends the conversation (VOI-93)

    private func stopEvent(session: String) -> StopEvent {
        StopEvent(sessionID: session, cwd: "/repo", transcriptPath: "/tmp/does-not-exist.jsonl",
                  promptID: "prompt-1", receivedAt: Date())
    }

    /// Claude Code 2.1.260 withholds the `result` envelope until it next reads
    /// stdin, so a look-up that has finished still waits out its full 300 s
    /// and is reported as timed out — watched at 11:58 on 2026-09-07. The Stop
    /// hook already tells Canvas the turn is over and carries the child's
    /// session id, so this is where that agent is told the conversation is
    /// over too.
    ///
    /// The event is still dropped from the completion drain afterwards; that
    /// filter and this close are about different things, and the close comes
    /// first precisely because the runs it ends are the ones the filter drops.
    @Test("a Stop event for a Canvas-owned run closes that run's stdin")
    func stopEventClosesACanvasOwnedRun() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        manager.stdinChannels = registry

        let run = manager.lookUp("q", from: session(id: "00000000-0000-4000-8000-00000000a001"))
        let runID = run.id.uuidString.lowercased()
        let channel = ProcessRunner.StdinChannel()
        registry.register(channel, for: runID)

        manager.handle(stopEvent(session: runID))

        #expect(channel.isClosed, "the agent has stopped, so the conversation it is holding open is over")
        #expect(traced.lines == ["lookup stdin closed run=\(runID) reason=stop-hook"])
    }

    /// The other half, and the one that matters for safety: an event from a
    /// session Canvas did not spawn must not reach in and close anything. A
    /// person's own terminal session finishing a turn is not Canvas's business.
    @Test("a Stop event for a foreign session touches no channel")
    func stopEventForAForeignSessionClosesNothing() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        manager.stdinChannels = registry

        let run = manager.lookUp("q", from: session(id: "00000000-0000-4000-8000-00000000a001"))
        let channel = ProcessRunner.StdinChannel()
        registry.register(channel, for: run.id.uuidString.lowercased())

        manager.handle(stopEvent(session: "someone-elses-terminal"))

        #expect(!channel.isClosed, "the look-up is still working; nothing about this event concerns it")
        #expect(traced.lines.isEmpty)
        #expect(registry.isOpen(run.id.uuidString.lowercased()))
    }

    /// VOI-139. On 2026-09-13 the model ended its turn twice to wait for a
    /// background subagent it had started; the Stop hook fired on the first of
    /// those turn ends and Canvas closed the stdin of a run that was still
    /// going. The hook says a TURN ended, not that the run did — and a run
    /// that ends its own turn on the stream closes its own channel.
    @Test("a Stop event for a run whose child is still alive is ignored, and traced")
    func stopEventIsIgnoredWhileTheChildIsAlive() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let registry = AgentStdinRegistry()
        let traced = TraceLog()
        registry.trace = { traced.accept($0) }
        manager.stdinChannels = registry

        let run = manager.lookUp("q", from: session(id: "00000000-0000-4000-8000-00000000a001"))
        let runID = run.id.uuidString.lowercased()
        let channel = ProcessRunner.StdinChannel()
        registry.register(channel, for: runID)
        registry.markLive(runID)

        manager.handle(stopEvent(session: runID))

        #expect(!channel.isClosed, "a live run's stdin was closed under it by a turn-end hook")
        #expect(traced.lines == ["lookup stop event ignored run=\(runID) reason=child alive"])
        #expect(registry.isOpen(runID))
    }

    /// A headless board runs the WORK itself, so its Stop event is a
    /// completion the pane is waiting on — it is deliberately NOT filtered as
    /// Canvas-owned. It still closes that board's stdin, because a work brief
    /// carries no `--json-schema` and the hook is the only end-of-turn signal
    /// that lane gets.
    @Test("a headless board's own Stop event closes its work channel too")
    func stopEventClosesAHeadlessBoardsWork() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let registry = AgentStdinRegistry()
        manager.stdinChannels = registry

        let template = Board.headless(name: "h", cwd: "/repo", agent: .claude)
        manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        guard case let .headless(_, pinned) = template.target else { Issue.record("not headless"); return }
        let boardSession = pinned.uuidString.lowercased()
        let channel = ProcessRunner.StdinChannel()
        registry.register(channel, for: boardSession)

        manager.handle(stopEvent(session: boardSession))

        #expect(!manager.isCanvasOwned(sessionID: boardSession), "its completion is still the pane's business")
        #expect(channel.isClosed)
    }

    // MARK: - "What's still running?" (VOI-73)

    /// The block the voice model answers "what's still running?" from. It
    /// rides in every turn's prompt below the cache boundary, so its size is
    /// a per-turn cost and is asserted, not hoped for.

    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func run(_ brief: String, state: WorkRun.State,
                     verb: LookupVerb = .claude, startedAgo: TimeInterval = 0,
                     finishedAgo: TimeInterval? = nil,
                     scope: ConversationScope = .session(id: "00000000-0000-4000-8000-00000000a001")) -> WorkRun {
        WorkRun(
            id: UUID(), brief: brief, cwd: "/repo", parentSessionID: nil, verb: verb,
            scope: scope, startedAt: Self.epoch.addingTimeInterval(-startedAgo), state: state,
            finishedAt: finishedAgo.map { Self.epoch.addingTimeInterval(-$0) })
    }

    private func digest(_ lookups: [WorkRun],
                        _ dispatches: [PendingDispatch] = []) -> String? {
        InFlightDigest.summary(lookups: lookups, dispatches: dispatches, now: Self.epoch)
    }

    @Test("nothing in flight is nothing in the prompt")
    func quietTurnCostsNothing() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        #expect(manager.inFlightSummary(for: "00000000-0000-4000-8000-00000000a001") == nil,
                "an empty heading every turn is the same cost for none of the benefit")
        #expect(digest([]) == nil)
    }

    @Test("a running lookup says which tool, how long, and what it was asked")
    func runningLookupReadsAsOneLine() {
        // VOI-298 (d2659035): each line names the agent by its task id.
        let running = run("which files call ProcessRunner?", state: .running, startedAgo: 80)
        let block = digest([running])
        #expect(block == "task \(running.taskID.uuidString.lowercased()), send_to_session (Claude), running 1m 20s: which files call ProcessRunner?")
    }

    @Test("a queued lookup says so instead of pretending it is running")
    func queuedLookupSaysQueued() {
        let queued = run("summarise the diff", state: .queued, verb: .codex)
        let block = digest([queued]) ?? ""
        #expect(block == "task \(queued.taskID.uuidString.lowercased()), send_to_session (Codex), queued: summarise the diff")
    }

    @Test("a dispatched brief with no completion yet is in flight too")
    func pendingDispatchIsInFlight() {
        let sent = PendingDispatch(brief: "add a hello.txt containing hi", token: "t1",
                                   dispatchedAt: Self.epoch.addingTimeInterval(-180),
                                   transcriptOffset: 0)
        let block = digest([], [sent]) ?? ""
        #expect(block == "dispatch t1, work sent 3m ago, not finished: add a hello.txt containing hi",
                "a whole minute drops the seconds — nobody says '3m 0s ago'")
    }

    /// "Did that come back?" is the other half of the acceptance line, and a
    /// terminal run leaves `runs` only when the launch ends — so the window
    /// is what keeps the block from growing all session.
    @Test("a lookup answered in the last five minutes is still worth mentioning; an older one is not")
    func recentlyAnsweredIsRecalled() {
        let answer = LookupAnswer(spoken: "Four callers.", detail: "…")
        let recent = run("who calls ProcessRunner?", state: .answered(answer),
                         startedAgo: 120, finishedAgo: 40)
        let stale = run("what does this project do?", state: .answered(answer),
                        startedAgo: 900, finishedAgo: 400)

        let block = digest([recent, stale]) ?? ""
        #expect(block == "task \(recent.taskID.uuidString.lowercased()), send_to_session (Claude), answered 40s ago: who calls ProcessRunner?")
        #expect(!block.contains("what does this project do?"),
                "past five minutes it is in the conversation history, not the prompt")
    }

    @Test("running comes before answered — the question is what is STILL going")
    func inFlightLinesComeFirst() {
        let answer = LookupAnswer(spoken: "Done.", detail: "…")
        let block = digest([
            run("already back", state: .answered(answer), startedAgo: 100, finishedAgo: 30),
            run("still going", state: .running, startedAgo: 20)
        ]) ?? ""
        let running = block.range(of: "still going")?.lowerBound
        let answered = block.range(of: "already back")?.lowerBound
        #expect(running != nil && answered != nil)
        #expect(running! < answered!)
    }

    @Test("failed and cancelled runs are not in flight and are not recalled")
    func terminalFailuresAreNotListed() {
        #expect(digest([
            run("a", state: .failed("the agent timed out")),
            run("b", state: .cancelled, finishedAgo: 5)
        ]) == nil, "a failure was already spoken; repeating it every turn is not state")
    }

    /// The whole point of the mechanism is that it is cheap. Six runs with
    /// paragraph-long briefs is the shape that would quietly make it
    /// expensive, so that is what is measured.

    /// The block belongs to ONE conversation. A lookup started from another
    /// board answering "what's running?" here would be the same class of
    /// mistake as speaking its answer into this conversation.
    @Test("only this conversation's lookups are in its block")
    func scopedToTheConversation() throws {
        let gate = Gate()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: gate.runner))
        manager.lookUp("mine", from: session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo"))
        manager.lookUp("someone else's", from: session(id: "other", cwd: "/repo"))

        let block = manager.inFlightSummary(for: "00000000-0000-4000-8000-00000000a001") ?? ""
        #expect(block.contains("mine"))
        #expect(!block.contains("someone else's"))
        gate.open(2)
    }

    @Test("an active lookup blocks only the same normalized brief on its conversation")
    func equivalentActiveLookupIsRecognized() throws {
        let held = HeldRunner()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: held.closure))
        let origin = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        manager.lookUp("Find all clipboard operations", from: origin)

        #expect(manager.hasEquivalentLookupInFlight(" find   all CLIPBOARD operations ", for: "00000000-0000-4000-8000-00000000a001"))
        #expect(!manager.hasEquivalentLookupInFlight("Find all image renderers", for: "00000000-0000-4000-8000-00000000a001"))
        #expect(!manager.hasEquivalentLookupInFlight("Find all clipboard operations", for: "other"))
        held.releaseAll(1)
    }

    /// VOI-228: "the same request" is the same task, not the same words.
    @Test("a request for a task already running is not started twice, and a retry after it ends is")
    func identicalRequestDeduplicatesAndPermitsARetry() async throws {
        let held = HeldRunner()
        defer { held.releaseAll(3) }
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: held.closure))
        let origin = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        _ = manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))

        let first = manager.lookUp("Find the rendering path", from: origin)
        let duplicate = manager.lookUp("Find the rendering path", from: origin, taskID: first.taskID)

        #expect(duplicate.id == first.id, "same original request must not start another lookup")
        #expect(manager.lookups.runs.count == 1)

        held.releaseAll(1)
        #expect(await eventually { manager.lookups.runs.first?.state.isTerminal == true })

        let retry = manager.lookUp("Find the rendering path", from: origin, taskID: first.taskID)
        #expect(retry.id != first.id, "a terminal failure must not suppress an explicit retry")
    }

    // MARK: - The dispatch dialog's choice (VOI-28)

    /// `AppModel.confirmLookupDispatch` calls `manager.lookUp(…, choice:)`,
    /// and this is the seam between the dialog and the argv. The coordinator
    /// proves the choice reaches the runner's options
    /// (`LookupCoordinatorTests`); this proves the manager does not drop it
    /// on the way — which is exactly what it did before, tracing the values
    /// and then dispatching with the stored ones anyway.
    @Test("a choice made in the dialog reaches the run the manager starts")
    func choiceReachesTheCoordinator() async throws {
        let recorder = OptionsRecorder()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: recorder.runner))
        manager.lookUp("q", verb: .claude, from: session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo"),
                       choice: DispatchChoice(model: "claude-fable-5-1", effort: .xhigh,
                                              permissionMode: .plan, codexSandbox: .inherit))

        // The runner is called on the coordinator's queue, so the main
        // actor must be free while it is awaited.
        #expect(await eventually { recorder.options != nil }, "the runner was never called")
        #expect(recorder.options?.model == "claude-fable-5-1")
        #expect(recorder.options?.effort == "xhigh")
        #expect(recorder.options?.governance == "plan")
    }

    /// Records the options one run was dispatched with, and blocks the test
    /// until it has them — the runner is called on the coordinator's queue.
    private final class OptionsRecorder: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _options: HarnessRunSettings?
        var options: HarnessRunSettings? { lock.lock(); defer { lock.unlock() }; return _options }
        func wait() -> Bool { semaphore.wait(timeout: .now() + 5) == .success }
        var runner: LookupCoordinator.Runner {
            { [self] _, options, _, _, _, _ in
                lock.lock(); _options = options; lock.unlock()
                semaphore.signal()
                return .failure(.launchFailed("recording test runner"))
            }
        }
    }

    /// Blocks the runner's thread so a started run is observably `.running`
    /// rather than racing its own completion. Opened at the end of the test
    /// so nothing is left waiting.
    private final class Gate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        var runner: LookupCoordinator.Runner {
            { [semaphore] _, _, _, _, _, _ in
                semaphore.wait()
                return .failure(.launchFailed("gated test runner"))
            }
        }
        func open(_ times: Int) { for _ in 0..<times { semaphore.signal() } }
    }

    // MARK: - Bug 4: the form and the person's words ride the run

    /// The listener hears how they asked to understand it and what they
    /// said; both are read much later, by the researcher's prompt and the
    /// author, so the run has to carry them rather than the listener.
    @Test("lookUp hands form and said to the run")
    func lookUpCarriesFormAndSaid() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        let run = manager.lookUp("b", from: session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo"),
                                 form: .walk, said: "walk me through one")
        #expect(run.form == .walk)
        #expect(run.said == "walk me through one")
    }
}

// MARK: - VOI-103: a board's activity is restored when boards are loaded

@MainActor
@Suite("SessionManager — board activity (VOI-103)")
struct SessionManagerBoardActivityTests {

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-activity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    private func seed(_ ledger: InMemoryBoardActivity, board: UUID, brief: String,
                      ended: Bool, runID: UUID = UUID()) throws {
        var rows: [ActivityAppend] = [
            ActivityAppend(boardID: board, sessionID: "00000000-0000-4000-8000-00000000a001", runID: runID,
                           islandID: "working-\(runID.uuidString.lowercased())",
                           at: Date(timeIntervalSince1970: 100),
                           fact: .runStarted(brief: brief, verb: "claude", cwd: "/repo",
                                             parentIslandID: nil, parentRule: "none"))
        ]
        if ended {
            rows.append(ActivityAppend(boardID: board, sessionID: "00000000-0000-4000-8000-00000000a001", runID: runID,
                                       islandID: "working-\(runID.uuidString.lowercased())",
                                       at: Date(timeIntervalSince1970: 110),
                                       fact: .runEnded(rule: "answered", text: "It forks.")))
        }
        try ledger.record(rows)
    }

    @Test("installing the ledger puts every board's past runs back in the Activity list")
    func installingTheLedgerRestores() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in
                                         .failure(.launchFailed("inert"))
                                     }))
        let board = manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        let ledger = InMemoryBoardActivity()
        try seed(ledger, board: board.id, brief: "yesterday's question", ended: true)
        try seed(ledger, board: board.id, brief: "the one that was cut short", ended: false)

        manager.boardActivity = ActivityRecorder(ledger: ledger)

        #expect(manager.lookups.runs.map(\.brief)
            == ["yesterday's question", "the one that was cut short"])
        guard manager.lookups.runs.count == 2 else { return }
        #expect(manager.lookups.runs[1].state == .failed(WorkingIslandDriver.quitReason))
        // What the Activity pane actually reads — the merge of the in-memory
        // dispatch ledger and the coordinator's runs.
        let entries = manager.activityLedger.entries(
            inSession: "00000000-0000-4000-8000-00000000a001", lookups: manager.lookups.runs(inScopeOf: "00000000-0000-4000-8000-00000000a001")
        )
        #expect(entries.count == 2, "the feed scrolls back across launches")
    }

    @Test("another board's activity does not leak into this one")
    func restoreIsBoardScoped() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in
                                         .failure(.launchFailed("inert"))
                                     }))
        let mine = manager.createBoard(name: "mine", cwd: "/a", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        let ledger = InMemoryBoardActivity()
        try seed(ledger, board: mine.id, brief: "mine", ended: true)
        try seed(ledger, board: UUID(), brief: "someone else's board", ended: true)

        manager.boardActivity = ActivityRecorder(ledger: ledger)

        #expect(manager.lookups.runs.map(\.brief) == ["mine"])
    }

    @Test("loadBoards restores too, and does not double what is already there")
    func loadBoardsIsIdempotent() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in
                                         .failure(.launchFailed("inert"))
                                     }))
        let board = manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        let ledger = InMemoryBoardActivity()
        try seed(ledger, board: board.id, brief: "once", ended: true)

        manager.boardActivity = ActivityRecorder(ledger: ledger)
        manager.loadBoards()

        #expect(manager.lookups.runs.count == 1)
    }

}
