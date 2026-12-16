import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Compose
@testable import Work
@testable import TestSupport

// VOI-71: the supervisor. Three at a time, journaled before spawn, every
// end state a sentence, cancel kills. Driven with a fake runner (a closure
// the test controls) and a fake ledger — no subprocess here; that is
// `LookupRunnerTests`' job.

private final class FakeLookupLedger: LookupLedger, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    var open: [OpenLookup] = []
    var log: [String] { lock.lock(); defer { lock.unlock() }; return _log }
    private func note(_ s: String) { lock.lock(); _log.append(s); lock.unlock() }

    func recordStarted(_ scope: ConversationScope, runID: UUID, brief: String, cwd: String, parentSessionID: String?, verb: LookupVerb) throws {
        note("started \(brief)")
    }
    func recordAnswered(_ scope: ConversationScope, runID: UUID, answer: LookupAnswer) throws {
        note("answered \(answer.spoken)")
    }
    func recordFailed(_ scope: ConversationScope, runID: UUID, reason: String) throws { note("failed \(reason)") }
    func recordCancelled(_ scope: ConversationScope, runID: UUID) throws { note("cancelled") }
    func openLookups() throws -> [OpenLookup] { open }
}

/// A runner the test can hold open and release, one call at a time.
private final class GatedRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [LookupRequest] = []
    /// The options each run was actually dispatched with (VOI-28). Recorded
    /// per run id rather than as a list, because the whole point of the
    /// per-run merge is that two runs in flight can differ.
    private var _options: [UUID: HarnessRunSettings] = [:]
    private var gates: [UUID: DispatchSemaphore] = [:]
    var result: Result<LookupAnswer, LookupFailure> = .success(.init(spoken: "s", detail: "d"))

    var calls: [LookupRequest] { lock.lock(); defer { lock.unlock() }; return _calls }

    func options(for runID: UUID) -> HarnessRunSettings? {
        lock.lock(); defer { lock.unlock() }; return _options[runID]
    }

    /// What the runner reports through `onActivity` before it answers —
    /// the stand-in for a real stream's tool-use lines.
    var activity: [String] = []

    var closure: LookupCoordinator.Runner {
        { [self] request, options, token, _, onActivity, _ in
            let gate = DispatchSemaphore(value: 0)
            lock.lock()
            _calls.append(request)
            _options[request.runID] = options
            gates[request.runID] = gate
            lock.unlock()
            // On the runner's own thread, exactly as ProcessRunner's reader
            // delivers them — the coordinator is what hops to the main actor.
            for line in activity { onActivity(line) }
            // Held until the test releases it or the token fires — a real
            // child would be killed by the token; here we just notice it.
            while gate.wait(timeout: .now() + 0.05) == .timedOut {
                if token.isCancelled { return .failure(.cancelled) }
            }
            lock.lock(); let r = result; lock.unlock()
            return r
        }
    }

    func release(_ runID: UUID) { lock.lock(); let g = gates[runID]; lock.unlock(); g?.signal() }
}

/// Polls on the main actor — the coordinator's state is main-actor-bound,
/// and `waitUntil` (Support) takes a nonisolated closure.
@MainActor
private func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

/// Records what a coordinator writes into a board's working memory (VOI-175).
private final class RecordingMemoryWriter: WorkingMemoryCacheWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var _writes: [String] = []
    var writes: [String] { lock.lock(); defer { lock.unlock() }; return _writes }

    func upsert(boardID: UUID, id: String, text: String, source: String) {
        lock.lock(); _writes.append("upsert \(id) source=\(source) \(text)"); lock.unlock()
    }
    func remove(boardID: UUID, id: String) {
        lock.lock(); _writes.append("remove \(id)"); lock.unlock()
    }
}

@MainActor
@Suite("LookupCoordinator")
struct LookupCoordinatorTests {
    private let scope = ConversationScope.session(id: "main")

    private func coordinator(ledger: FakeLookupLedger = FakeLookupLedger(), runner: GatedRunner) -> LookupCoordinator {
        LookupCoordinator(ledger: ledger, runner: runner.closure)
    }

    /// A board with a real empty folder (no git): a run that may change files there is the board's change run,
    /// one at a time per board.
    private func changeBoard(_ c: LookupCoordinator) throws -> (board: UUID, folder: String) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc-board-\(UUID().uuidString)/repo", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let board = UUID()
        c.boardFolder = { id in id == board ? folder.path : nil }
        return (board, folder.path)
    }

    /// VOI-28's dispatch defect, in a test. The owner watched one spoken
    /// question dispatch a look-up immediately AND again when he confirmed
    /// the permission prompt behind it — two agents, two working islands,
    /// two answers, for one question. Whatever asks twice, the coordinator
    /// is the one place that can refuse. Since VOI-228 the refusal is by
    /// task identity, not by the brief's words: a dispatch redelivered for a
    /// task that is already running is the SAME look-up.
    @Test("a redelivered dispatch of a task already in flight is not dispatched a second time")
    func identicalBriefInFlightIsNotDispatchedTwice() async {
        let ledger = FakeLookupLedger(), runner = GatedRunner()
        let c = coordinator(ledger: ledger, runner: runner)
        var started: [UUID] = []
        let runEvents = RunEventSpy(observing: c)
        defer { withExtendedLifetime(runEvents) {} }
        runEvents.onStarted = { started.append($0.id) }

        let first = c.start(brief: "callers of X", cwd: "/r", parentSessionID: "main", scope: scope)
        let second = c.start(brief: "callers of X", cwd: "/r", parentSessionID: "main", scope: scope,
                             taskID: first.taskID)

        #expect(second.id == first.id, "the second ask joins the run already answering it")
        #expect(c.runs.count == 1)
        #expect(started == [first.id], "one working island, not two")
        #expect(ledger.log == ["started callers of X"], "and one journal row")
        #expect(await eventually { runner.calls.count == 1 })

        // Once it has answered, the same question may be asked again — this
        // is a de-duplicator, not a cache.
        runner.release(first.id)
        #expect(await eventually { c.runs.first?.state == .answered(.init(spoken: "s", detail: "d")) })
        let third = c.start(brief: "callers of X", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(third.id != first.id)
        runner.release(third.id)
    }

    @Test("the same brief can be rerouted to a different model")
    func sameBriefWithDifferentModelStartsReplacement() async {
        let runner = GatedRunner()
        let c = coordinator(runner: runner)
        let sonnet = DispatchChoice(model: "claude-sonnet-5", effort: .modelDefault,
                                    permissionMode: .auto, codexSandbox: .inherit)
        let opus = DispatchChoice(model: "claude-opus-5", effort: .modelDefault,
                                  permissionMode: .auto, codexSandbox: .inherit)

        let first = c.start(brief: "build image drop", cwd: "/r", parentSessionID: "main",
                            scope: scope, verb: .claude, choice: sonnet)
        let replacement = c.start(brief: "build image drop", cwd: "/r", parentSessionID: "main",
                                  scope: scope, verb: .claude, choice: opus, taskID: first.taskID)

        #expect(replacement.id != first.id)
        #expect(replacement.taskID == first.taskID, "a reroute is a new run of the same task")
        #expect(replacement.model == "claude-opus-5")
        #expect(c.runs.count == 2)
        runner.release(first.id)
        runner.release(replacement.id)
    }

    /// VOI-99. The relatedness claim is decided at the tool call and read
    /// much later, when `WorkingIslandDriver` mints the island — so the run
    /// is what has to carry it. Both fields default to "no claim", because a
    /// caller that says nothing must never draw an arrow.
    @Test("a run carries the island a click came from")
    func runCarriesItsOrigin() async {
        let runner = GatedRunner()
        let c = coordinator(runner: runner)

        let plain = c.start(brief: "callers of X", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(plain.originIslandID == nil)

        let followUp = c.start(brief: "and who calls that?", cwd: "/r", parentSessionID: "main",
                               scope: scope, originIslandID: "answer-1")
        #expect(followUp.originIslandID == "answer-1")
        #expect(c.runs.first(where: { $0.id == followUp.id })?.originIslandID == "answer-1",
                "the stored run, not just the returned copy")

        runner.release(plain.id)
        runner.release(followUp.id)
    }

    /// VOI-54. A run started from an anchored turn is an answer about one
    /// document, at one block — read much later, when the answer is written,
    /// so the run is what carries it. A caller that says nothing carries
    /// nothing: an unanchored answer mints an island of its own.
    @Test("a run carries the document and block its question was anchored to")
    func runCarriesItsSubject() async {
        let runner = GatedRunner()
        let c = coordinator(runner: runner)

        let plain = c.start(brief: "callers of X", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(plain.result.amends == nil)

        let anchored = c.start(brief: "why does it fork?", cwd: "/r", parentSessionID: "main", scope: scope,
                               result: ResultDestination(amends: Address(surface: "answer-1", part: "s2")))
        #expect(anchored.result.amends == Address(surface: "answer-1", part: "s2"))
        #expect(c.runs.first(where: { $0.id == anchored.id })?.result.amends?.part == "s2",
                "the stored run, not just the returned copy")

        runner.release(plain.id)
        runner.release(anchored.id)
    }

    @Test("a lookup is journaled before the runner is asked to spawn")
    func journalsBeforeSpawn() async {
        let ledger = FakeLookupLedger(), runner = GatedRunner()
        let c = coordinator(ledger: ledger, runner: runner)
        let run = c.start(brief: "callers of X", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(ledger.log == ["started callers of X"], "the record exists before any process does")
        #expect(run.state == .running)
        #expect(await eventually { runner.calls.count == 1 })
        runner.release(run.id)
        #expect(await eventually { c.runs.first?.state == .answered(.init(spoken: "s", detail: "d")) })
    }

    /// Owner's ruling, 2026-11-25: there is no limit on how many runs go at
    /// once. Five started together all reach the runner while none has ended.
    @Test("five runs started together all start at once; none waits")
    func noCap() async {
        let runner = GatedRunner()
        let c = coordinator(runner: runner)
        let runs = (1...5).map { c.start(brief: "q\($0)", cwd: "/r", parentSessionID: "main", scope: scope) }
        #expect(runs.allSatisfy { $0.state == .running })
        #expect(await eventually { runner.calls.count == 5 })
        #expect(Set(runner.calls.map(\.brief)) == Set((1...5).map { "q\($0)" }))
        #expect(c.runs.allSatisfy { $0.state == .running })
        runs.forEach { runner.release($0.id) }
        #expect(await eventually { c.runs.allSatisfy { $0.state.isTerminal } })
    }

    @Test("an answer reaches the ledger, the run, and the caller — once")
    func answerFlows() async {
        let ledger = FakeLookupLedger(), runner = GatedRunner()
        let c = coordinator(ledger: ledger, runner: runner)
        final class Box: @unchecked Sendable { var answered: [String] = [] }
        let box = Box()
        let runEvents = RunEventSpy(observing: c)
        defer { withExtendedLifetime(runEvents) {} }
        runEvents.onAnswered = { _, answer in box.answered.append(answer.spoken) }
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { runner.calls.count == 1 })
        runner.release(run.id)
        #expect(await eventually { box.answered == ["s"] })
        #expect(ledger.log == ["started q", "answered s"])
        #expect(c.runs.first?.state == .answered(.init(spoken: "s", detail: "d")))
    }

    @Test("a failure is a sentence — in the ledger, on the run, and to the caller")
    func failureSpeaks() async {
        let ledger = FakeLookupLedger(), runner = GatedRunner()
        runner.result = .failure(.idle(seconds: 120, partial: nil))
        let c = coordinator(ledger: ledger, runner: runner)
        final class Box: @unchecked Sendable { var failed: [String] = [] }
        let box = Box()
        let runEvents = RunEventSpy(observing: c)
        defer { withExtendedLifetime(runEvents) {} }
        runEvents.onFailed = { _, reason in box.failed.append(reason) }
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { runner.calls.count == 1 })
        runner.release(run.id)
        #expect(await eventually { box.failed.count == 1 })
        #expect(box.failed.first?.contains("went quiet") == true)
        #expect(ledger.log.last?.hasPrefix("failed") == true)
        guard case .failed = c.runs.first?.state else { Issue.record("expected failed"); return }
    }

    /// VOI-98: a hand-run's log has to say which RULE ended each run, not
    /// leave the reader to infer it from the wording of a sentence written
    /// for the ear. "It went quiet" and "the person cancelled" and "the
    /// agent failed" are three different things to go and fix.
    @Test("the trace names the rule that ended a run that went quiet")
    func traceNamesTheIdleRule() async {
        let runner = GatedRunner()
        runner.result = .failure(.idle(seconds: 120, partial: nil))
        let c = coordinator(runner: runner)
        final class Box: @unchecked Sendable { var traced: [String] = [] }
        let box = Box()
        c.trace = { line in Task { @MainActor in box.traced.append(line) } }

        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { runner.calls.count == 1 })
        runner.release(run.id)

        #expect(await eventually {
            box.traced.contains { $0.contains("lookup ended") && $0.contains("rule=idle") && $0.contains("silent=120s") }
        }, "traced: \(box.traced)")
    }

    @Test("an answered run and a cancelled run name their own rules too")
    func traceNamesTheOtherRules() async {
        let answering = GatedRunner()
        let a = coordinator(runner: answering)
        final class Box: @unchecked Sendable { var traced: [String] = [] }
        let answered = Box()
        a.trace = { line in Task { @MainActor in answered.traced.append(line) } }
        let first = a.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { answering.calls.count == 1 })
        answering.release(first.id)
        #expect(await eventually {
            answered.traced.contains { $0.contains("lookup ended") && $0.contains("rule=answered") }
        }, "traced: \(answered.traced)")

        let hanging = GatedRunner()
        let b = coordinator(runner: hanging)
        let cancelled = Box()
        b.trace = { line in Task { @MainActor in cancelled.traced.append(line) } }
        let second = b.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { hanging.calls.count == 1 })
        b.cancel(second.id)
        #expect(await eventually {
            cancelled.traced.contains { $0.contains("lookup ended") && $0.contains("rule=cancelled") }
        }, "traced: \(cancelled.traced)")
    }

    @Test("cancelling a running lookup fires its token and records cancelled")
    func cancelRunning() async {
        let ledger = FakeLookupLedger(), runner = GatedRunner()
        let c = coordinator(ledger: ledger, runner: runner)
        final class Box: @unchecked Sendable { var cancelled = 0 }
        let box = Box()
        let runEvents = RunEventSpy(observing: c)
        defer { withExtendedLifetime(runEvents) {} }
        runEvents.onCancelled = { _ in box.cancelled += 1 }
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { runner.calls.count == 1 })
        c.cancel(run.id)
        #expect(await eventually { c.runs.first?.state == .cancelled })
        #expect(ledger.log == ["started q", "cancelled"])
        #expect(box.cancelled == 1)
    }

    @Test("cancelling a change run held behind its board's change run never spawns it")
    func cancelHeldChangeRun() async throws {
        let runner = GatedRunner()
        let c = coordinator(runner: runner)
        let (board, folder) = try changeBoard(c)
        let onBoard = ConversationScope.board(id: board, sessionID: "main")
        let first = c.start(brief: "q1", cwd: folder, parentSessionID: nil, scope: onBoard)
        let second = c.start(brief: "q2", cwd: folder, parentSessionID: nil, scope: onBoard)
        #expect(await eventually { runner.calls.count == 1 })
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(runner.calls.count == 1, "one change run per board: the second is held")
        c.cancel(second.id)
        #expect(c.runs.first { $0.id == second.id }?.state == .cancelled)
        runner.release(first.id)
        #expect(await eventually { c.runs.first { $0.id == first.id }?.state.isTerminal == true })
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(runner.calls.count == 1, "the cancelled run must not start when the board's change run ends")
    }

    @Test("lookups left open by a previous launch are closed with a sentence")
    func closesOrphansAtLaunch() {
        let ledger = FakeLookupLedger()
        let orphan = UUID()
        ledger.open = [OpenLookup(runID: orphan, sessionID: "main", boardID: nil, brief: "old", cwd: "/r",
                                  parentSessionID: "main", verb: .claude, startedAt: Date())]
        let c = coordinator(ledger: ledger, runner: GatedRunner())
        #expect(ledger.log == ["failed Canvas restarted while it was running"])
        guard case let .failed(reason) = c.runs.first?.state else { Issue.record("expected failed"); return }
        #expect(reason.contains("restarted"))
        #expect(c.isCanvasRun(sessionID: orphan.uuidString.lowercased()), "its Stop event may still arrive")
    }

    @Test("the verb travels from start() to the runner's request")
    func verbTravels() async {
        let runner = GatedRunner()
        let c = coordinator(runner: runner)
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope, verb: .claude)
        #expect(await eventually { runner.calls.count == 1 })
        #expect(runner.calls.first?.verb == .claude)
        #expect(run.verb == .claude)
        runner.release(run.id)
    }

    // MARK: - The live feed (VOI-71)

    @Test("what the run is doing reaches the run, in order, while it is still running")
    func activityAccumulates() async {
        let runner = GatedRunner()
        runner.activity = ["Reading README.md", "Searching for 'ProcessRunner'"]
        let c = coordinator(runner: runner)
        final class Box: @unchecked Sendable { var traced: [String] = [] }
        let box = Box()
        c.trace = { line in Task { @MainActor in box.traced.append(line) } }
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { c.runs.first?.activity.count == 2 })
        #expect(c.runs.first?.activity == ["Reading README.md", "Searching for 'ProcessRunner'"])
        #expect(c.runs.first?.latestActivity == "Searching for 'ProcessRunner'")
        #expect(c.runs.first?.state == .running, "the feed arrives before the answer, not with it")
        #expect(await eventually { box.traced.contains { $0.contains("lookup activity") && $0.contains("Reading README.md") } })
        runner.release(run.id)
        #expect(await eventually { c.runs.first?.state.isTerminal == true })
        #expect(c.runs.first?.activity.count == 2, "the answer does not erase what got it there")
    }

    @Test("a chatty run keeps only its last 200 lines")
    func activityIsCapped() async {
        let runner = GatedRunner()
        runner.activity = (1...260).map { "Reading file\($0).swift" }
        let c = coordinator(runner: runner)
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { c.runs.first?.activity.count == 200 })
        #expect(c.runs.first?.activity.first == "Reading file61.swift", "the oldest lines fall off the front")
        #expect(c.runs.first?.latestActivity == "Reading file260.swift")
        runner.release(run.id)
    }

    @Test("a run that said nothing has no latest line")
    func noActivityNoLatest() {
        let c = coordinator(runner: GatedRunner())
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(c.runs.first { $0.id == run.id }?.activity.isEmpty == true)
        #expect(c.runs.first { $0.id == run.id }?.latestActivity == nil)
    }

    @Test("raw events reach the run, capped, and onEvent fires per event")
    func rawEvents() async {
        let coordinator = LookupCoordinator(ledger: nil, runner: { _, _, _, _, _, onRaw in
            for i in 0..<(LookupCoordinator.maxEvents + 5) {
                onRaw(AgentStreamEvent(kind: .text(text: "line \(i)"), at: Date()))
            }
            return .success(LookupAnswer(spoken: "ok", detail: "ok", costUSD: nil, sessionID: nil))
        })
        var seen = 0
        let runEvents = RunEventSpy(observing: coordinator)
        defer { withExtendedLifetime(runEvents) {} }
        runEvents.onEvent = { _, _ in seen += 1 }
        let run = coordinator.start(brief: "b", cwd: "/tmp", parentSessionID: nil, scope: .session(id: "s"))
        #expect(await eventually { coordinator.runs.first { $0.id == run.id }?.state.isTerminal == true })
        let finished = coordinator.runs.first { $0.id == run.id }!
        #expect(finished.events.count == LookupCoordinator.maxEvents)
        #expect(finished.events.first?.kind == .text(text: "line 5"))
        #expect(seen == LookupCoordinator.maxEvents + 5)
    }

    @Test("a run id is recognised as Canvas's own, in either case; a stranger is not")
    func recognisesOwnRuns() {
        let c = coordinator(runner: GatedRunner())
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(c.isCanvasRun(sessionID: run.id.uuidString.lowercased()))
        #expect(c.isCanvasRun(sessionID: run.id.uuidString))
        #expect(!c.isCanvasRun(sessionID: UUID().uuidString))
    }

    // MARK: - A resident run is correlated by the session it ran under (VOI-132)

    /// A run that resumes the board's session does not run under its own run
    /// id, so the run id is not what its Stop event carries back. Everything
    /// that matches an event to a run has to follow the session instead, or
    /// the resident lane's completions would read as the user's own.
    @Test("a resident run is Canvas's own by the session it resumed, not by its run id")
    func residentRunIsOwnedBySession() {
        let c = coordinator(runner: GatedRunner())
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: nil,
                          resumeID: "sess-1", scope: scope)
        #expect(run.sessionID == "sess-1")
        #expect(c.isCanvasRun(sessionID: "sess-1"))
        #expect(c.isCanvasRun(sessionID: "SESS-1"))
        #expect(!c.isCanvasRun(sessionID: run.id.uuidString.lowercased()),
                "nothing ever runs under that id, so an event carrying it is not this run")
    }

    @Test("a run that resumes nothing still runs under its own id")
    func nonResidentRunSessionIsItsRunID() {
        let c = coordinator(runner: GatedRunner())
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(run.sessionID == run.id.uuidString.lowercased())
    }

    @Test("the session to resume travels from start() to the runner's request")
    func resumeSessionTravels() async {
        let runner = GatedRunner()
        let c = coordinator(runner: runner)
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main",
                          resumeID: "sess-1", scope: scope)
        #expect(await eventually { runner.calls.count == 1 })
        #expect(runner.calls.first?.resumeID == "sess-1")
        #expect(runner.calls.first?.sessionID == "sess-1")
        runner.release(run.id)
    }

    // MARK: - Continuations by capability (VOI-190)

    /// Codex learns its thread after the run, so a Codex run that resumes a
    /// thread still runs under its own run id, and the thread it reports is
    /// handed back through `onSessionKnown`.
    @Test("a Codex run resuming a thread runs under its run id and reports the thread it learned")
    func codexContinuationIsLearnedAfterTheRun() async {
        let runner = GatedRunner()
        runner.result = .success(.init(spoken: "s", detail: "d", sessionID: "thread-2"))
        let c = coordinator(runner: runner)
        var learned: [String] = []
        c.onSessionKnown = { _, id in learned.append(id) }
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: "main",
                          resumeID: "thread-1", scope: scope, verb: .codex)
        #expect(run.sessionID == run.id.uuidString.lowercased())
        #expect(await eventually { runner.calls.count == 1 })
        #expect(runner.calls.first?.resumeID == "thread-1")
        #expect(runner.calls.first?.sessionID == run.id.uuidString.lowercased())
        runner.release(run.id)
        #expect(await eventually { learned == ["thread-2"] })
    }

    @Test("a harness with no registered adapter fails with a sentence, never reaching another agent")
    func unregisteredHarnessFails() async {
        let c = LookupCoordinator(ledger: FakeLookupLedger(),
                                  registry: HarnessRegistry([ClaudeHarness()], default: .claude))
        let run = c.start(brief: "q", cwd: "/r", parentSessionID: nil, scope: scope, verb: .codex)
        #expect(await eventually { c.runs.first { $0.id == run.id }?.state.isTerminal == true })
        #expect(c.runs.first { $0.id == run.id }?.state
                == .failed(LookupFailure.harnessUnavailable(.codex).spokenReason))
    }

    // MARK: - Per-run dispatch options (VOI-28)

    /// The dialog's whole point. Before this, `AppModel.confirmLookupDispatch`
    /// traced the person's choice and then dispatched with the stored options
    /// anyway — the picker was cosmetic. A choice has to reach the argv of
    /// THIS run.
    private func pinnedCoordinator(_ runner: GatedRunner) -> LookupCoordinator {
        LookupCoordinator(
            ledger: FakeLookupLedger(),
            settings: [.claude: HarnessRunSettings(model: "coordinator-default", governance: "auto"),
                       .codex: HarnessRunSettings(model: "coordinator-codex-default")],
            runner: runner.closure)
    }

    @Test("a choice reaches the options this run is dispatched with")
    func choiceReachesTheRunnerForThatRun() async {
        let runner = GatedRunner()
        let coordinator = pinnedCoordinator(runner)
        let run = coordinator.start(
            brief: "q", cwd: "/repo", parentSessionID: nil, scope: scope, verb: .claude,
            choice: DispatchChoice(model: "claude-opus-5", effort: .max,
                                   permissionMode: .plan, codexSandbox: .inherit))

        #expect(await eventually { runner.options(for: run.id) != nil })
        let options = runner.options(for: run.id)
        #expect(options?.model == "claude-opus-5")
        #expect(options?.effort == "max")
        #expect(options?.governance == "plan")
        coordinator.cancel(run.id)
    }

    @Test("a Codex choice reaches the codex options — model, effort and sandbox")
    func codexChoiceReachesTheCodexOptions() async {
        let runner = GatedRunner()
        let coordinator = pinnedCoordinator(runner)
        let run = coordinator.start(
            brief: "q", cwd: "/repo", parentSessionID: nil, scope: scope, verb: .codex,
            choice: DispatchChoice(model: ModelCatalog.ID.gpt56Terra, effort: .minimal,
                                   permissionMode: .auto, codexSandbox: .readOnly))

        #expect(await eventually { runner.options(for: run.id) != nil })
        let options = runner.options(for: run.id)
        #expect(options?.model == ModelCatalog.ID.gpt56Terra)
        #expect(options?.effort == "none", "a saved legacy choice cannot crash Terra at launch")
        #expect(options?.governance == "read-only")
        coordinator.cancel(run.id)
    }

    /// A choice belongs to one run. `options` is the coordinator's own
    /// state, so overriding it in place would silently make one person's
    /// one-off bypass-permissions run the setting for every look-up after it.
    @Test("a choice does not leak into the next run")
    func choiceDoesNotLeakIntoTheNextRun() async {
        let runner = GatedRunner()
        let coordinator = pinnedCoordinator(runner)
        let chosen = coordinator.start(
            brief: "first", cwd: "/repo", parentSessionID: nil, scope: scope, verb: .claude,
            choice: DispatchChoice(model: "claude-opus-5", effort: .max,
                                   permissionMode: .bypass, codexSandbox: .inherit))
        #expect(await eventually { runner.options(for: chosen.id) != nil })

        let plain = coordinator.start(brief: "second", cwd: "/repo", parentSessionID: nil, scope: scope)
        #expect(await eventually { runner.options(for: plain.id) != nil })
        let options = runner.options(for: plain.id)
        #expect(options?.model == "coordinator-default", "the settings-backed default is back")
        #expect(options?.effort == nil)
        #expect(options?.governance == "auto", "bypassPermissions did not become the new normal")
        coordinator.cancel(chosen.id)
        coordinator.cancel(plain.id)
    }

    /// The merge happens at `start`, the dispatch happens at `pump` — which
    /// can be minutes later on a busy coordinator. A run that waited must go
    /// out with the choice it was MADE with, not with whatever the last
    /// dispatched run happened to choose.
    @Test("a held change run still carries its own choice when it is finally dispatched")
    func heldRunKeepsItsOwnChoice() async throws {
        let runner = GatedRunner()
        let coordinator = pinnedCoordinator(runner)
        let (board, folder) = try changeBoard(coordinator)
        let scope = ConversationScope.board(id: board, sessionID: "main")
        let first = coordinator.start(
            brief: "first", cwd: folder, parentSessionID: nil, scope: scope, verb: .claude,
            choice: DispatchChoice(model: "claude-haiku-4-5", effort: .low,
                                   permissionMode: .auto, codexSandbox: .inherit))
        #expect(await eventually { runner.options(for: first.id) != nil })

        let queued = coordinator.start(
            brief: "second", cwd: folder, parentSessionID: nil, scope: scope, verb: .claude,
            choice: DispatchChoice(model: "claude-fable-5-1", effort: .xhigh,
                                   permissionMode: .ask, codexSandbox: .inherit))
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(runner.options(for: queued.id) == nil, "held behind the board's change run")

        runner.release(first.id)
        #expect(await eventually { runner.options(for: queued.id) != nil })
        let options = runner.options(for: queued.id)
        #expect(options?.model == "claude-fable-5-1")
        #expect(options?.effort == "xhigh")
        #expect(options?.governance == "default")
        coordinator.cancel(queued.id)
    }
    // MARK: - The dispatch writer (VOI-175)

    @Test("a brief that leaves writes an in-flight entry, and the answer replaces it")
    func dispatchWritesInFlightThenAnswer() async {
        let runner = GatedRunner()
        runner.result = .success(.init(spoken: "Six frames.", detail: "d",
                                       units: [LookupUnit(kind: .claim, title: "Six frames, 480 ms")]))
        let c = coordinator(runner: runner)
        let memory = RecordingMemoryWriter()
        c.workingMemory = memory
        let board = UUID()

        let run = c.start(brief: "how long is the runway?", cwd: "/r", parentSessionID: "main",
                          scope: .board(id: board, sessionID: "main"))
        let id = DispatchMemoryEntry.id(runID: run.id)
        #expect(memory.writes.count == 1)
        #expect(memory.writes[0].hasPrefix("upsert \(id) source=dispatch In flight: how long is the runway? — sent "))

        #expect(await eventually { runner.calls.count == 1 })
        runner.release(run.id)
        #expect(await eventually { memory.writes.count == 2 })
        #expect(memory.writes[1].hasPrefix("upsert \(id) source=dispatch # DURABLE RESEARCH BRIEF\n"
                                           + "## Requested outcome\nhow long is the runway?\n"
                                           + "## Answer\nSix frames.\n"))
        #expect(memory.writes[1].contains("- [claim] Six frames, 480 ms"))
        #expect(memory.writes[1].contains("Continue this topic through the board's existing background-agent session"))
    }

    @Test("a run that fails or is cancelled takes its in-flight entry away")
    func dispatchRemovesOnFailure() async {
        let runner = GatedRunner()
        runner.result = .failure(.idle(seconds: 20, partial: nil))
        let c = coordinator(runner: runner)
        let memory = RecordingMemoryWriter()
        c.workingMemory = memory

        let run = c.start(brief: "a question", cwd: "/r", parentSessionID: "main",
                          scope: .board(id: UUID(), sessionID: "main"))
        #expect(await eventually { runner.calls.count == 1 })
        #expect(await eventually { runner.calls.count == 1 })
        runner.release(run.id)
        #expect(await eventually { memory.writes.count == 2 })
        #expect(memory.writes[1] == "remove \(DispatchMemoryEntry.id(runID: run.id))")
    }

    @Test("a run outside a board writes nothing")
    func dispatchOutsideABoardWritesNothing() async {
        let runner = GatedRunner()
        let c = coordinator(runner: runner)
        let memory = RecordingMemoryWriter()
        c.workingMemory = memory

        let run = c.start(brief: "a question", cwd: "/r", parentSessionID: "main", scope: scope)
        #expect(await eventually { runner.calls.count == 1 })
        runner.release(run.id)
        #expect(await eventually { c.runs.first?.state.isTerminal == true })
        #expect(memory.writes.isEmpty)
    }
}

// MARK: - VOI-103: the pane's scrollback survives a relaunch

@MainActor
@Suite("LookupCoordinator — restore (VOI-103)")
struct LookupCoordinatorRestoreTests {

    private let board = UUID()

    private func entry(_ brief: String, rule: String?, outcome: String = "",
                       runID: UUID = UUID(), started: Double = 100) -> ActivityRun {
        ActivityRun(runID: runID, boardID: board, sessionID: "sess-1",
                    islandID: "working-\(runID.uuidString.lowercased())", brief: brief,
                    verb: .claude, cwd: "/repo", startedAt: Date(timeIntervalSince1970: started),
                    lastAt: Date(timeIntervalSince1970: started + 10), rule: rule, outcome: outcome)
    }

    @Test("every terminal rule comes back as the state it was")
    func restoresTerminalStates() {
        let coordinator = LookupCoordinator()
        let result = coordinator.restore([
            entry("answered one", rule: "answered", outcome: "It forks.", started: 100),
            entry("cancelled one", rule: "cancelled", started: 200),
            entry("failed one", rule: "failed", outcome: "the agent exited with status 1", started: 300),
            entry("quiet one", rule: "idle", outcome: "it went quiet for 120 seconds", started: 400)
        ])

        #expect(result == (added: 4, interrupted: 0))
        #expect(coordinator.runs.map(\.brief)
            == ["answered one", "cancelled one", "failed one", "quiet one"], "oldest first")
        #expect(coordinator.runs.allSatisfy { $0.state.isTerminal })
        guard coordinator.runs.count == 4 else { return }
        if case let .answered(answer) = coordinator.runs[0].state {
            #expect(answer.spoken == "It forks.")
        } else {
            Issue.record("expected .answered, got \(coordinator.runs[0].state)")
        }
        #expect(coordinator.runs[1].state == .cancelled)
        #expect(coordinator.runs[2].state == .failed("the agent exited with status 1"))
        #expect(coordinator.runs[3].state == .failed("it went quiet for 120 seconds"))
    }

    @Test("a run with no terminal row failed when Canvas quit, and says so")
    func restoresAnInterruptedRun() {
        let coordinator = LookupCoordinator()
        let result = coordinator.restore([entry("half-done", rule: nil)])

        #expect(result == (added: 1, interrupted: 1))
        #expect(coordinator.runs.first?.state == .failed(WorkingIslandDriver.quitReason))
        #expect(coordinator.runs.first?.finishedAt == Date(timeIntervalSince1970: 110))
    }

    /// VOI-54. The ledger row a restore is built from has never carried a
    /// subject and does not start now: the pane's scrollback is a record of
    /// what was ASKED, and a restored run that claimed a document would send
    /// a later answer into an island this launch has not seen.
    @Test("a restored run has no subject — the row never carried one")
    func restoredRunsCarryNoSubject() {
        let coordinator = LookupCoordinator()
        _ = coordinator.restore([entry("answered one", rule: "answered", outcome: "It forks.")])

        #expect(coordinator.runs.first?.result.amends == nil)
    }

    @Test("restoring twice adds a run once — the pane is rebuilt, not doubled")
    func restoreIsIdempotent() {
        let coordinator = LookupCoordinator()
        let one = entry("only once", rule: "answered", outcome: "yes")
        #expect(coordinator.restore([one]).added == 1)
        #expect(coordinator.restore([one]).added == 0)
        #expect(coordinator.runs.count == 1)
    }

    @Test("a restored run is scoped to its board, so the Activity list finds it")
    func restoredRunKeepsItsScope() {
        let coordinator = LookupCoordinator()
        coordinator.restore([entry("scoped", rule: "answered", outcome: "yes")])
        #expect(coordinator.runs.first?.scope == .board(id: board, sessionID: "sess-1"))
        #expect(coordinator.runs(inScopeOf: "sess-1").count == 1)
    }

    @Test("only the newest maxRestoredRuns come back — a board worked on for months is not unbounded")
    func restoreIsCapped() {
        let coordinator = LookupCoordinator()
        let many = (0..<(LookupCoordinator.maxRestoredRuns + 20)).map {
            entry("run \($0)", rule: "answered", outcome: "x", started: Double($0))
        }
        #expect(coordinator.restore(many).added == LookupCoordinator.maxRestoredRuns)
        #expect(coordinator.runs.first?.brief == "run 20", "the oldest twenty are the end that was dropped")
    }

}
