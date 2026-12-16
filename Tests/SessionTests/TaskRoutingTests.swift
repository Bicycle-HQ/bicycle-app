import Foundation
import Testing
@testable import Base
@testable import Work
@testable import TestSupport

// VOI-228 at the session manager: the v69 sequence, and the author's NEEDS
// question from the Wave 1 hand run, each against a run that is genuinely
// still working.

/// Holds every run until released; answers with a fixed detail.
private final class HeldAnswerRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [UUID: DispatchSemaphore] = [:]
    private var released: Set<UUID> = []
    private var emitters: [UUID: @Sendable (AgentStreamEvent) -> Void] = [:]

    var closure: LookupCoordinator.Runner {
        { [self] request, _, token, _, _, onRawEvent in
            let gate = DispatchSemaphore(value: 0)
            lock.lock(); gates[request.runID] = gate; emitters[request.runID] = onRawEvent; if released.remove(request.runID) != nil { gate.signal() }; lock.unlock()
            while gate.wait(timeout: .now() + 0.05) == .timedOut {
                if token.isCancelled { return .failure(.cancelled) }
            }
            return .success(LookupAnswer(spoken: "Done.", detail: "32 files changed in PR 43.", sessionID: "thread-43"))
        }
    }

    /// One turn's result on a running run, as the CLI prints it after a
    /// delivered message.
    func emitResult(_ runID: UUID, _ text: String) {
        lock.lock(); let emit = emitters[runID]; lock.unlock()
        emit?(AgentStreamEvent(kind: .result(isError: false, costUSD: nil, text: text), at: Date()))
    }

    /// The agent's first words, after which its session exists.
    func emitText(_ runID: UUID, _ text: String) {
        lock.lock(); let emit = emitters[runID]; lock.unlock()
        emit?(AgentStreamEvent(kind: .text(text: text), at: Date()))
    }

    /// A release that arrives before the run reached the runner is kept, so
    /// the run answers as soon as it gets there.
    func release(_ runID: UUID) {
        lock.lock(); let g = gates[runID]; if g == nil { released.insert(runID) }; lock.unlock(); g?.signal()
    }
}

@MainActor
private func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

@MainActor
@Suite("SessionManager — tasks")
struct TaskRoutingTests {

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-tasks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    private func session(id: String, cwd: String = "/tmp") -> AgentSession {
        let json = """
        [{"pid":123,"cwd":"\(cwd)","kind":"interactive","sessionId":"\(id)","name":"scooter","status":"idle"}]
        """
        return try! JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
    }

    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var _texts: [String] = []
        var texts: [String] { lock.lock(); defer { lock.unlock() }; return _texts }
        func accept(_ text: String) { lock.lock(); _texts.append(text); lock.unlock() }
    }

    /// The proposal for the v69 turn. Owner's ruling, 2026-10-24 (d7de3ff3):
    /// the words never make a yes; Jev's `task_action` confirm arrives as
    /// `.confirm`, and the word-based proposal is `.open`.
    private static let v69Proposal = TaskProposal.confirm

    @Test("v69: \"Can you build this feature?\" then \"For now, yes.\" is one run")
    func dispatchThenYesIsOneRun() async throws {
        let runner = HeldAnswerRunner(), sent = Sent()
        let lookups = LookupCoordinator(runner: runner.closure)
        lookups.messenger = { _, text in sent.accept(text); return true }
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")

        let first = manager.lookUp("Can you build this feature?", verb: .claude, from: main)
        #expect(await eventually { lookups.runs.first?.state == .running })

        #expect(manager.routeDispatch(brief: "For now, yes.", utterance: "For now, yes.",
                                      proposal: Self.v69Proposal, from: main) == .event(.delivered(runID: first.id)))
        #expect(lookups.runs.count == 1, "the yes started a second agent")
        #expect(sent.texts.count == 1)

        // New work while the task runs is still new work.
        #expect(manager.routeDispatch(brief: "Review PR 44", utterance: "Review PR 44",
                                      proposal: .open, from: main) == .openTask)
        runner.release(first.id)
    }

    @Test("a yes to a held offer opens a new task even while another is open")
    func heldOfferYesIsNewWork() async throws {
        let runner = HeldAnswerRunner(), sent = Sent()
        let lookups = LookupCoordinator(runner: runner.closure)
        lookups.messenger = { _, text in sent.accept(text); return true }
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        let first = manager.lookUp("Build the feature", verb: .claude, from: main)
        #expect(await eventually { lookups.runs.first?.state == .running })

        let input = TaskEvent.dispatchInput(
            brief: "Review PR 44\n\nThe person then said, when asked whether to send an agent: yes",
            understood: "u", utterance: "yes", heldRequest: "Review PR 44", proposal: .openFromOffer)
        #expect(manager.routeDispatch(brief: input["brief"]!, utterance: "yes",
                                      proposal: TaskEvent.proposal(in: input), from: main) == .openTask)
        #expect(sent.texts.isEmpty, "the open task swallowed the yes")
        runner.release(first.id)
    }

    @Test("a yes the router turned into new work opens a task; it does not confirm the running one")
    func routerExpandedYesIsNewWork() async throws {
        let runner = HeldAnswerRunner(), sent = Sent()
        let lookups = LookupCoordinator(runner: runner.closure)
        lookups.messenger = { _, text in sent.accept(text); return true }
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        let first = manager.lookUp("Build the feature", verb: .claude, from: main)
        #expect(await eventually { lookups.runs.first?.state == .running })

        #expect(manager.routeDispatch(brief: "Check whether the migration ran", utterance: "Yes.",
                                      proposal: .open, from: main) == .openTask)
        #expect(sent.texts.isEmpty)
        runner.release(first.id)
    }

    @Test("a refinement goes to the open task; a confirmation with nothing open is dropped, never dispatched")
    func refinementAndNoTask() async throws {
        let runner = HeldAnswerRunner(), sent = Sent()
        let lookups = LookupCoordinator(runner: runner.closure)
        lookups.messenger = { _, text in sent.accept(text); return true }
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")

        #expect(manager.routeDispatch(brief: "yes", utterance: "yes", proposal: .confirm, from: main)
                == .dropConfirmation, "nothing open, nothing to confirm, and no agent for a yes")
        #expect(lookups.runs.isEmpty)

        let run = manager.lookUp("Build the feature", verb: .claude, from: main)
        #expect(await eventually { lookups.runs.first?.state == .running })
        #expect(manager.routeDispatch(brief: "also check the tests", utterance: "also check the tests",
                                      proposal: .refine, from: main) == .event(.delivered(runID: run.id)))
        #expect(sent.texts.first?.contains("also check the tests") == true)
        #expect(lookups.runs.count == 1)
        runner.release(run.id)
    }

    /// Wave 2, session C: a bare yes with no task open is dropped. Owner's
    /// ruling, 2026-10-24 (d7de3ff3): whether a turn is a yes comes from the
    /// proposal (Jev's confirm), never from the words, and an explicit
    /// `.open` always opens a task. A yes to a held offer still opens its task.
    @Test("a bare yes proposed as new work with nothing open is dropped; a yes to an offer opens a task")
    func bareYesAsNewWorkIsDropped() throws {
        let lookups = LookupCoordinator(runner: HeldAnswerRunner().closure)
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")

        #expect(manager.routeDispatch(brief: "Yes.", utterance: "Yes.", proposal: .confirm, from: main)
                == .dropConfirmation)
        #expect(manager.routeDispatch(brief: "yes", utterance: nil, proposal: .confirm, from: main)
                == .dropConfirmation)
        #expect(manager.routeDispatch(brief: "Yes.", utterance: "Yes.", proposal: .open, from: main)
                == .openTask, "an explicit open always opens a task")
        #expect(manager.routeDispatch(brief: "Make a video: how the gate works", utterance: "yes",
                                      proposal: .openFromOffer, from: main) == .openTask)
        #expect(manager.routeDispatch(brief: "Yes, make a video of it", utterance: "Yes, make a video of it",
                                      proposal: .open, from: main) == .openTask)
        #expect(lookups.runs.isEmpty)
    }

    /// Seen after Wave 1: the author's NEEDS question went to the board agent
    /// as a second, cold run. Re-review: delivering it into the person's run
    /// would make the author's answer the person's. It runs on its own, as
    /// a fork of the open task's session, so it has everything the task read
    /// and the person's run receives nothing.
    @Test("the author's question about a running task's island forks the task's session and sends the task nothing")
    func authorQuestionForksTheOpenTask() async throws {
        let runner = HeldAnswerRunner(), sent = Sent()
        let lookups = LookupCoordinator(runner: runner.closure)
        lookups.messenger = { _, text in sent.accept(text); return true }
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        _ = manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))

        let choice = DispatchChoice(model: "claude-opus-5", effort: .high,
                                    permissionMode: .auto, codexSandbox: .inherit)
        let task = manager.lookUp("Go over PR 43 file by file", verb: .claude, from: main, choice: choice)
        #expect(await eventually { lookups.runs.first?.state == .running })
        #expect(await eventually {
            runner.emitText(task.id, "Reading the files.")
            return manager.boards.first?.session(ofRun: task.id) != nil
        })

        async let detail = manager.askBoardAgent("What are the changed files in PR 43?", from: main,
                                                 islandID: WorkRun.workingIslandID(for: task))
        #expect(await eventually { lookups.runs.count == 2 })
        let byAuthor = try #require(lookups.runs.last)
        #expect(byAuthor.purpose == .author)
        #expect(byAuthor.parentSessionID == task.sessionID, "the author's run forks the task's session")
        #expect(byAuthor.resumeID == nil, "a fork, never a second writer on the task's session")
        #expect(byAuthor.taskID != task.taskID)
        #expect(sent.texts.isEmpty, "the person's run was sent the author's question")
        runner.release(byAuthor.id)
        #expect(await detail == "32 files changed in PR 43.")
        #expect(lookups.runs.first?.state == .running, "the task kept working")
        runner.release(task.id)
    }

    /// Re-review 5: under "confirm everything" a refinement is released
    /// without asking because it names running work. If that work has ended
    /// by the time it arrives, it is new work, and new work is asked about.
    @Test("a refinement that finds no open task asks first when every dispatch is confirmed")
    func refinementWithNoTaskAsksUnderConfirmEverything() async throws {
        let runner = HeldAnswerRunner()
        let lookups = LookupCoordinator(runner: runner.closure)
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        #expect(manager.routeDispatch(brief: "also check the tests", utterance: "also check the tests",
                                      proposal: .refine, from: main, confirmsNewWork: true) == .needsConfirmation)
        #expect(manager.routeDispatch(brief: "also check the tests", utterance: "also check the tests",
                                      proposal: .refine, from: main) == .openTask)
        #expect(lookups.runs.isEmpty)
    }

    @Test("with no task open, the author's question runs on the board's own agent")
    func authorQuestionWithNoTask() async throws {
        let runner = HeldAnswerRunner()
        let lookups = LookupCoordinator(runner: runner.closure)
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        _ = manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))

        async let detail = manager.askBoardAgent("What changed?", from: main)
        #expect(await eventually { lookups.runs.count == 1 })
        let run = try #require(lookups.runs.first)
        #expect(run.purpose == .author)
        runner.release(run.id)
        #expect(await detail == "32 files changed in PR 43.")
    }

    // MARK: - A3: a follow-up reuses a finished task

    /// /tmp/post-wave1-refactor-v1.log: Codex run 57f8c9b9 ("Finish over file
    /// by file.", about PR 43) answered with the 32 files. "Can you explain to
    /// me each of them file by file?" then started run bae567ac, a third
    /// agent. It refers back and names nothing new, so it goes to the task
    /// that answered, resuming its thread.
    private func finishedPR43Task() async throws -> (SessionManager, LookupCoordinator, HeldAnswerRunner,
                                                      AgentSession, WorkRun) {
        let runner = HeldAnswerRunner()
        let lookups = LookupCoordinator(runner: runner.closure)
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        _ = manager.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        let first = manager.lookUp("Finish over file by file. (Subject: PR 43)", verb: .codex, from: main)
        runner.release(first.id)
        #expect(await eventually { lookups.tasks.first?.state == .done })
        return (manager, lookups, runner, main, first)
    }

    @Test("v1 log: \"explain each of them file by file\" after the PR 43 answer resumes that task")
    func followUpResumesTheFinishedTask() async throws {
        let (manager, lookups, runner, main, first) = try await finishedPR43Task()
        let route = manager.routeDispatch(brief: "Can you explain to me each of them file by file?",
                                          utterance: "Can you explain to me each of them file by file?",
                                          proposal: .open, from: main)
        guard case let .event(.resumed(runID)) = route else {
            Issue.record("expected the finished task to be resumed, got \(route)"); return
        }
        #expect(lookups.runs.count == 2)
        let resumed = try #require(lookups.runs.first { $0.id == runID })
        #expect(resumed.taskID == first.taskID, "a new unrelated task")
        #expect(resumed.resumeID == "thread-43", "the task's thread, not a fresh agent")
        #expect(resumed.brief.contains("each of them file by file"))
        runner.release(runID)
    }

    /// Hand run v18: a refine that started a new run of the breadth first
    /// search task hung its working island off the portfolio island, the
    /// latest one minted. The new run names the task's own island instead.
    @Test("a later run of a task names the task's own island as its parent island")
    func resumedRunNamesTheTaskIsland() async throws {
        let (manager, lookups, runner, main, first) = try await finishedPR43Task()
        let route = manager.routeDispatch(brief: "Can you explain to me each of them file by file?",
                                          utterance: "Can you explain to me each of them file by file?",
                                          proposal: .open, from: main)
        guard case let .event(.resumed(runID)) = route else {
            Issue.record("expected the finished task to be resumed, got \(route)"); return
        }
        let resumed = try #require(lookups.runs.first { $0.id == runID })
        #expect(first.result.hangsOff == nil, "a task's first run has no earlier island")
        #expect(resumed.result.hangsOff == WorkRun.workingIslandID(for: first))
        runner.release(runID)
    }

    /// Review M1: the finished agent asked "Want me to apply the fix?".
    @Test("\"Yes, do it.\" after a task finished resumes it; \"Yes.\" alone is dropped")
    func yesDoItResumesTheFinishedTask() async throws {
        let (manager, lookups, runner, main, first) = try await finishedPR43Task()
        // A bare yes is Jev's confirm (d7de3ff3); with no task open it is dropped.
        #expect(manager.routeDispatch(brief: "Yes.", utterance: "Yes.", proposal: .confirm, from: main)
                == .dropConfirmation)
        let route = manager.routeDispatch(brief: "Yes, do it.", utterance: "Yes, do it.",
                                          proposal: .open, from: main)
        guard case let .event(.resumed(runID)) = route else {
            Issue.record("expected a resume, got \(route)"); return
        }
        #expect(lookups.runs.first { $0.id == runID }?.taskID == first.taskID)
        runner.release(runID)
    }

    @Test("a follow-up that names the finished task's subject resumes it")
    func followUpNamingTheSubjectResumesTheTask() async throws {
        let (manager, lookups, runner, main, first) = try await finishedPR43Task()
        let route = manager.routeDispatch(brief: "Go deeper on the PR 43 storage changes",
                                          utterance: "Go deeper on the PR 43 storage changes",
                                          proposal: .open, from: main)
        guard case let .event(.resumed(runID)) = route else {
            Issue.record("expected a resume, got \(route)"); return
        }
        #expect(lookups.runs.first { $0.id == runID }?.taskID == first.taskID)
        runner.release(runID)
    }

    @Test("a new request, or one after the window, opens a new task")
    func newWorkStaysNew() async throws {
        let (manager, lookups, _, main, _) = try await finishedPR43Task()
        #expect(manager.routeDispatch(brief: "Review PR 44", utterance: "Review PR 44",
                                      proposal: .open, from: main) == .openTask)
        #expect(lookups.runs.count == 1)
    }

    // MARK: - A4: a video is a background task

    @Test("a video request opens one task; \"make it shorter\" refines it and starts no run")
    func videoTaskTakesItsRefinement() async throws {
        let runner = HeldAnswerRunner(), sent = Sent()
        let lookups = LookupCoordinator(runner: runner.closure)
        lookups.messenger = { _, text in sent.accept(text); return true }
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        #expect(TaskEvent.isVideoRequest("Make a video of this."))
        #expect(manager.routeDispatch(brief: "Make a video of this.", utterance: "Make a video of this.",
                                      proposal: .open, from: main) == .openTask)
        let video = manager.lookUp("Make a video of this.", verb: .claude, from: main)
        #expect(await eventually { lookups.runs.first?.state == .running })

        #expect(manager.routeDispatch(brief: "Make it shorter", utterance: "Make it shorter",
                                      proposal: .open, from: main) == .event(.delivered(runID: video.id)))
        #expect(sent.texts.first?.contains("Make it shorter") == true)
        #expect(lookups.runs.count == 1)
        #expect(lookups.tasks.count == 1)
        runner.release(video.id)
    }

    // MARK: - Final review 5: refer-back over-matching

    @Test("while a task runs, a long pronoun request and a video request are new tasks")
    func runningTaskDoesNotSwallowNewWork() async throws {
        let runner = HeldAnswerRunner(), sent = Sent()
        let lookups = LookupCoordinator(runner: runner.closure)
        lookups.messenger = { _, text in sent.accept(text); return true }
        let manager = SessionManager(boardStore: try scratchStore(), lookups: lookups)
        let main = session(id: "00000000-0000-4000-8000-00000000a001", cwd: "/repo")
        let task = manager.lookUp("Fix the image paste", verb: .claude, from: main)
        #expect(await eventually { lookups.runs.first?.state == .running })
        #expect(manager.routeDispatch(brief: "can you check why it crashes on launch",
                                      utterance: "can you check why it crashes on launch",
                                      proposal: .open, from: main) == .openTask)
        #expect(manager.routeDispatch(brief: "make a video of it", utterance: "make a video of it",
                                      proposal: .open, from: main) == .openTask)
        #expect(sent.texts.isEmpty)
        runner.release(task.id)
    }
}
