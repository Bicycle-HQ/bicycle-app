import Foundation
import Testing
@testable import Base
@testable import Work
@testable import TestSupport

// VOI-228: a dispatch opens a task; a confirmation, refinement, cancel or
// question is an event sent to that task, never a new run. Driven with a
// runner the test holds open, so a run is genuinely still working when the
// event arrives.

/// A runner each run of which waits until the test releases it.
private final class HeldTaskRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [UUID: DispatchSemaphore] = [:]
    private var released: Set<UUID> = []
    private var _requests: [LookupRequest] = []
    private var emitters: [UUID: @Sendable (AgentStreamEvent) -> Void] = [:]
    var answer = LookupAnswer(spoken: "built", detail: "the feature is built", sessionID: "thread-1")

    var requests: [LookupRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    var closure: LookupCoordinator.Runner {
        { [self] request, _, token, _, _, onRawEvent in
            let gate = DispatchSemaphore(value: 0)
            lock.lock(); gates[request.runID] = gate; emitters[request.runID] = onRawEvent; if released.remove(request.runID) != nil { gate.signal() }; _requests.append(request); let answer = self.answer; lock.unlock()
            while gate.wait(timeout: .now() + 0.05) == .timedOut {
                if token.isCancelled { return .failure(.cancelled) }
            }
            return .success(answer)
        }
    }

    /// Puts one stream event on a running run, as its runner's reader would.
    func emit(_ runID: UUID, _ event: AgentStreamEvent) {
        lock.lock(); let emit = emitters[runID]; lock.unlock(); emit?(event)
    }

    /// A release that arrives before the run reached the runner is kept, so
    /// the run answers as soon as it gets there.
    func release(_ runID: UUID) {
        lock.lock(); let g = gates[runID]; if g == nil { released.insert(runID) }; lock.unlock(); g?.signal()
    }
}

/// What the coordinator handed the running agent, by session.
private final class Messages: @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [(session: String, text: String)] = []
    /// False stands in for a run whose stdin is gone or whose answer is
    /// already claimed: nothing is sent.
    var accepts = true
    var sent: [(session: String, text: String)] { lock.lock(); defer { lock.unlock() }; return _sent }
    var messenger: @Sendable (String, String) -> Bool {
        { [self] session, text in
            lock.lock(); defer { lock.unlock() }
            guard accepts else { return false }
            _sent.append((session, text)); return true
        }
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

@Suite("WorkTask — words and the one builder")
struct WorkTaskWordsTests {

    @Test("a bare yes presses the dispatch sheet; a yes with a request in it does not")
    func confirmations() {
        #expect(TaskEvent.isPlainYesToDispatchSheet("For now, yes."))
        #expect(TaskEvent.isPlainYesToDispatchSheet("yes"))
        #expect(TaskEvent.isPlainYesToDispatchSheet("Go ahead."))
        #expect(TaskEvent.isPlainYesToDispatchSheet("Sure, do it."))
        #expect(!TaskEvent.isPlainYesToDispatchSheet("Yes, and check the tests too."))
        #expect(!TaskEvent.isPlainYesToDispatchSheet("Can you build this feature?"))
        #expect(!TaskEvent.isPlainYesToDispatchSheet(""))
    }

    @Test("resolve: an offer's yes is new work; a yes is read from its words and brief")
    func resolve() {
        let task = WorkTask(id: UUID(), brief: "Can you build this feature?", scope: .session(id: "s"),
                            verb: .claude, cwd: "/r")
        // A yes to a held offer: Canvas wrote `.open`, and the open task
        // must not swallow it.
        #expect(TaskEvent.resolve(proposal: .open, utterance: "yes", brief: "Review PR 44\n\nThe person then said: yes",
                                  openTask: task) == nil)
        // An offer's yes (`.openFromOffer`) is always new work.
        #expect(TaskEvent.resolve(proposal: .openFromOffer, utterance: "For now, yes.", brief: "For now, yes.",
                                  openTask: task) == nil)
        // The model's own call carries no proposal: no event.
        #expect(TaskEvent.resolve(proposal: nil, utterance: "Yes.", brief: "Check whether the migration ran",
                                  openTask: task) == nil)
        #expect(TaskEvent.resolve(proposal: .confirm, utterance: "yes", brief: "yes",
                                  openTask: task) == .confirm(by: WorkTask.person))
        #expect(TaskEvent.resolve(proposal: .refine, utterance: "also check the tests", brief: "x",
                                  openTask: task) == .refine("also check the tests", by: WorkTask.person))
        #expect(TaskEvent.resolve(proposal: .confirm, utterance: "yes", brief: "yes", openTask: nil) == nil)
    }

    @Test("the one builder writes the send_to_session input, the proposal and the routes")
    func builder() {
        let input = TaskEvent.dispatchInput(brief: "b", understood: "u", utterance: "said",
                                            heldRequest: "held", proposal: .refine,
                                            heldRouteFields: ["_background_model": "held-model", "x": "held"],
                                            routeFields: ["_background_model": "spoken-model"])
        #expect(input["brief"] == "b")
        #expect(input["understood"] == "u")
        #expect(input[VoiceTool.intentKey] == DispatchIntent.change.rawValue)
        #expect(input[VoiceTool.dispatchUtteranceKey] == "said")
        #expect(input[VoiceTool.heldRequestKey] == "held")
        #expect(TaskEvent.proposal(in: input) == .refine)
        #expect(input["_background_model"] == "spoken-model", "a route named this turn wins")
        #expect(input["x"] == "held")
        let plain = TaskEvent.dispatchInput(brief: "b", understood: "u", utterance: "said")
        #expect(plain[TaskEvent.proposalKey] == "open", "Canvas always says what it built")
        #expect(TaskEvent.proposal(in: plain) == .open)
        #expect(TaskEvent.proposal(in: ["brief": "b"]) == nil, "the model's own call says nothing")
    }

    @Test("a video request is recognised; talk about video is not")
    func videoRequests() {
        #expect(TaskEvent.isVideoRequest("Make a video of this."))
        #expect(TaskEvent.isVideoRequest("Can you create a short video explaining it?"))
        #expect(!TaskEvent.isVideoRequest("What is a video codec?"))
        #expect(!TaskEvent.isVideoRequest("Make the island shorter"))
        #expect(!TaskEvent.isVideoRequest("What do you think of the video?"))
        #expect(!TaskEvent.isVideoRequest("Do you have a video on this?"))
        #expect(!TaskEvent.isVideoRequest("How do I record a video?"))
    }

    /// Final review 3 and 5: the refine reading of an `.open` turn.
    @Test("make it shorter refines even with a kept subject; long, routed or video turns do not")
    func openRefineReading() {
        let task = WorkTask(id: UUID(), brief: "Make a video of this.", scope: .session(id: "s"),
                            verb: .claude, cwd: "/r")
        #expect(TaskEvent.resolve(proposal: .open, utterance: "Make it shorter",
                                  brief: "Make it shorter (Subject: PR 43)", openTask: task)
                == .refine("Make it shorter", by: WorkTask.person))
        #expect(TaskEvent.resolve(proposal: .open, utterance: nil, brief: "Make it shorter (Subject: PR 43)",
                                  openTask: task) == .refine("Make it shorter", by: WorkTask.person),
                "with no utterance the words are the brief without its kept subject")
        #expect(TaskEvent.resolve(proposal: .open, utterance: "Make it shorter", brief: "Make it shorter",
                                  openTask: task, namesRoute: true) == nil, "a named route is new work")
        #expect(TaskEvent.resolve(proposal: .open, utterance: "make a video of it", brief: "make a video of it",
                                  openTask: task) == nil, "a video request is its own task")
        #expect(TaskEvent.resolve(proposal: .open, utterance: "can you check why it crashes on launch",
                                  brief: "can you check why it crashes on launch", openTask: task) == nil)
        // Owner's ruling 2026-10-24 (d7de3ff3): a yes is the proposal
        // `.confirm`, never read from the words.
        #expect(TaskEvent.resolve(proposal: .open, utterance: "For now, yes.",
                                  brief: "For now, yes. (Subject: PR 43)", openTask: task) == nil)
        #expect(TaskEvent.resolve(proposal: .confirm, utterance: "For now, yes.",
                                  brief: "For now, yes. (Subject: PR 43)", openTask: task)
                == .confirm(by: WorkTask.person))
    }

    /// Final review 6: a spoken yes presses the dispatch sheet waiting on
    /// the board, whatever is running.
    @Test("a bare yes answers a waiting sheet; an offer's yes or a request does not")
    func yesAnswersAWaitingSheet() {
        #expect(TaskEvent.answersPendingSheet(utterance: "Yes.", brief: "Yes.", proposal: nil, sheetWaiting: true))
        #expect(TaskEvent.answersPendingSheet(utterance: "Go ahead", brief: "Go ahead", proposal: .confirm,
                                              sheetWaiting: true))
        #expect(!TaskEvent.answersPendingSheet(utterance: "Yes.", brief: "Yes.", proposal: .confirm,
                                               sheetWaiting: false))
        #expect(!TaskEvent.answersPendingSheet(utterance: "yes", brief: "Review PR 44", proposal: .openFromOffer,
                                               sheetWaiting: true))
        #expect(!TaskEvent.answersPendingSheet(utterance: "Review PR 44", brief: "Review PR 44", proposal: .open,
                                               sheetWaiting: true))
    }

}

@MainActor
@Suite("WorkTask — the coordinator")
struct WorkTaskCoordinatorTests {
    private let scope = ConversationScope.session(id: "main")

    private func coordinator(_ runner: HeldTaskRunner, messages: Messages = Messages()) -> LookupCoordinator {
        let c = LookupCoordinator(runner: runner.closure)
        c.messenger = messages.messenger
        return c
    }

    @Test("every run has a task, and a dispatch opens one")
    func dispatchOpensATask() async {
        let runner = HeldTaskRunner()
        let c = coordinator(runner)
        let run = c.start(brief: "Can you build this feature?", cwd: "/r", parentSessionID: nil, scope: scope)
        let task = c.tasks.first { $0.id == run.taskID }
        #expect(task?.runs == [run.id])
        #expect(task?.state == .open)
        #expect(task?.brief == "Can you build this feature?")
        #expect(c.openTask(in: scope)?.id == run.taskID)
        runner.release(run.id)
        #expect(await eventually { c.tasks.first?.state == .done })
        #expect(c.openTask(in: scope) == nil)
    }

    @Test("the same words twice are two tasks; the same task twice is one run")
    func taskIdentityReplacesStringDedup() async {
        let runner = HeldTaskRunner()
        let c = coordinator(runner)
        let first = c.start(brief: "callers of X", cwd: "/r", parentSessionID: nil, scope: scope)
        let second = c.start(brief: "callers of X", cwd: "/r", parentSessionID: nil, scope: scope)
        #expect(second.id != first.id, "identical words are not the same task")
        #expect(second.taskID != first.taskID)
        let redelivered = c.start(brief: "callers of X", cwd: "/r", parentSessionID: nil, scope: scope,
                                  taskID: first.taskID)
        #expect(redelivered.id == first.id, "a redelivered dispatch of an open task joins its run")
        #expect(c.runs.count == 2)
        runner.release(first.id); runner.release(second.id)
    }

    @Test("v69: a confirmation while a task is open is delivered to it and starts no run")
    func confirmationReachesTheTask() async {
        let runner = HeldTaskRunner(), messages = Messages()
        let c = coordinator(runner, messages: messages)
        let run = c.start(brief: "Can you build this feature?", cwd: "/r", parentSessionID: nil,
                          scope: scope, verb: .claude)
        #expect(await eventually { c.runs.first?.state == .running })
        let outcome = c.send(.confirm(by: WorkTask.person), to: run.taskID)
        #expect(outcome == .delivered(runID: run.id))
        #expect(c.runs.count == 1, "a yes never mints a run")
        #expect(messages.sent.map(\.session) == [run.sessionID])
        #expect(c.tasks.first?.events == [.confirm(by: WorkTask.person)])
        runner.release(run.id)
    }

    @Test("a refinement reaches the running agent as a message")
    func refinementReachesTheAgent() async {
        let runner = HeldTaskRunner(), messages = Messages()
        let c = coordinator(runner, messages: messages)
        let run = c.start(brief: "Build the feature", cwd: "/r", parentSessionID: nil, scope: scope, verb: .claude)
        #expect(await eventually { c.runs.first?.state == .running })
        #expect(c.send(.refine("also check the tests", by: WorkTask.person), to: run.taskID)
                == .delivered(runID: run.id))
        #expect(messages.sent.first?.text.contains("also check the tests") == true)
        #expect(c.runs.count == 1)
        runner.release(run.id)
    }

    @Test("a harness that cannot take messages mid-run resumes the task's own session afterwards, never forking")
    func refinementWithoutMidRunInputResumesTheTask() async {
        let runner = HeldTaskRunner(), messages = Messages()
        let c = coordinator(runner, messages: messages)
        var order: [String] = []
        c.onClosed = { order.append("closed \($0.id)") }
        let runEvents = RunEventSpy(observing: c)
        defer { withExtendedLifetime(runEvents) {} }
        runEvents.onStarted = { order.append("started \($0.id)") }
        let run = c.start(brief: "Build the feature", cwd: "/r", parentSessionID: "board-session",
                          scope: scope, verb: .codex)
        #expect(await eventually { c.runs.first?.state == .running })
        #expect(c.send(.refine("also check the tests", by: WorkTask.person), to: run.taskID)
                == .queued(runID: run.id))
        #expect(messages.sent.isEmpty, "Codex has no channel to take it")
        #expect(c.runs.count == 1, "nothing starts while the run is working")

        runner.release(run.id)
        #expect(await eventually { c.runs.count == 2 })
        guard c.runs.count == 2 else { return }
        let followUp = c.runs[1]
        #expect(followUp.taskID == run.taskID)
        #expect(followUp.resumeID == "thread-1", "the task's continuation, learned from its run")
        #expect(followUp.parentSessionID == nil, "a resumed task forks nothing")
        #expect(followUp.brief.contains("also check the tests"))
        #expect(c.tasks.first?.runs == [run.id, followUp.id])
        #expect(order == ["started \(run.id)", "closed \(run.id)", "started \(followUp.id)"],
                "the previous run closes before the next one starts")
        #expect(c.tasks.first?.state == .open)
        runner.release(followUp.id)
        #expect(await eventually { c.tasks.first?.state == .done })
    }

    @Test("a confirmation to a harness that cannot take messages is recorded, and still starts nothing")
    func confirmationWithoutMidRunInput() async {
        let runner = HeldTaskRunner(), messages = Messages()
        let c = coordinator(runner, messages: messages)
        let run = c.start(brief: "Build the feature", cwd: "/r", parentSessionID: nil, scope: scope, verb: .codex)
        #expect(await eventually { c.runs.first?.state == .running })
        #expect(c.send(.confirm(by: WorkTask.person), to: run.taskID) == .recorded)
        runner.release(run.id)
        #expect(await eventually { c.tasks.first?.state == .done })
        #expect(c.runs.count == 1)
    }

    @Test("a cancel stops the open task's run and closes the task")
    func cancelStopsTheRun() async {
        let runner = HeldTaskRunner()
        let c = coordinator(runner)
        let run = c.start(brief: "Build the feature", cwd: "/r", parentSessionID: nil, scope: scope, verb: .claude)
        #expect(await eventually { c.runs.first?.state == .running })
        #expect(c.send(.cancel(by: WorkTask.person), to: run.taskID) == .cancelled)
        #expect(c.runs.first?.state == .cancelled)
        #expect(c.tasks.first?.state == .cancelled)
        #expect(c.send(.confirm(by: WorkTask.person), to: run.taskID) == .noOpenTask)
    }

    @Test("a question to the task waits for the task's answer")
    func askAgentWaitsForTheTask() async {
        let runner = HeldTaskRunner(), messages = Messages()
        let c = coordinator(runner, messages: messages)
        let run = c.start(brief: "Review PR 43", cwd: "/r", parentSessionID: nil, scope: scope, verb: .claude)
        #expect(await eventually { c.runs.first?.state == .running })
        #expect(c.send(.askAgent("Which files changed?", by: WorkTask.author), to: run.taskID)
                == .delivered(runID: run.id))
        #expect(messages.sent.first?.text.contains("Which files changed?") == true)
        async let answer = c.answer(for: run.id)
        runner.release(run.id)
        #expect(await answer?.detail == "the feature is built")
        #expect(c.runs.count == 1)
    }

    @Test("a task on one board is not the open task of another board on the same session")
    func openTaskIsPerBoard() async {
        let runner = HeldTaskRunner()
        let c = coordinator(runner)
        let boardA = UUID(), boardB = UUID()
        let run = c.start(brief: "Build the feature", cwd: "/r", parentSessionID: nil,
                          scope: .board(id: boardA, sessionID: "shared"))
        #expect(c.openTask(in: .board(id: boardA, sessionID: "shared"))?.id == run.taskID)
        #expect(c.openTask(in: .board(id: boardB, sessionID: "shared")) == nil)
        runner.release(run.id)
    }

    @Test("a task resumed cold keeps its request")
    func coldResumeKeepsTheRequest() async {
        let runner = HeldTaskRunner(), messages = Messages()
        messages.accepts = false
        let c = coordinator(runner, messages: messages)
        // Claude, but its stdin is gone: the refinement waits. The task's
        // session has no transcript on disk, so the resumed run starts cold.
        let run = c.start(brief: "Build the image drop feature", cwd: "/no-such-repo-\(UUID())",
                          parentSessionID: nil, scope: scope, verb: .claude)
        #expect(await eventually { c.runs.first?.state == .running })
        #expect(c.send(.refine("also check the tests", by: WorkTask.person), to: run.taskID)
                == .queued(runID: run.id))
        runner.release(run.id)
        #expect(await eventually { c.runs.count == 2 })
        guard c.runs.count == 2 else { return }
        #expect(c.runs[1].resumeID == nil)
        #expect(c.runs[1].brief.contains("Build the image drop feature"), "a cold run must be told the request")
        #expect(c.runs[1].brief.contains("also check the tests"))
        runner.release(c.runs[1].id)
    }

    @Test("a live task stays open after its run answers")
    func liveTaskStaysOpen() async {
        let runner = HeldTaskRunner()
        let c = coordinator(runner)
        let run = c.start(brief: "Q3 sales by region", cwd: "/r", parentSessionID: nil, scope: scope, live: true)
        #expect(c.tasks.first?.state == .live)
        runner.release(run.id)
        #expect(await eventually { c.runs.first?.state.isTerminal == true })
        #expect(c.tasks.first?.state == .live)
        #expect(c.openTask(in: scope) == nil, "a live task with nothing running takes no yes or refinement")
    }
}

@Suite("WorkTask — consent events (VOI-231)")
struct TaskEventConsentTests {

    @Test("an agent asking consent is addressed to the person, not the agent")
    func needsConsent() {
        let event = TaskEvent.needsConsent(.send, question: "Send the email to Priya?", by: .agent("lookup"))
        #expect(event.name == "needsConsent")
        #expect(event.actor == .agent("lookup"))
        #expect(event.messageToAgent == nil)
    }

    @Test("a yes tells the agent to go ahead")
    func consentGranted() {
        let event = TaskEvent.consentAnswer(granted: true, .publish, by: WorkTask.person)
        #expect(event.name == "consentAnswer")
        #expect(event.actor == WorkTask.person)
        let message = event.messageToAgent ?? ""
        #expect(message.contains("yes"))
        #expect(message.contains("go ahead"))
        #expect(message.contains(Effect.publish.spoken))
    }

    @Test("a no tells the agent to skip that action and continue the rest of the task")
    func consentRefused() {
        let event = TaskEvent.consentAnswer(granted: false, .delete, by: WorkTask.person)
        let message = event.messageToAgent ?? ""
        #expect(message.contains("no"))
        #expect(message.contains("skip that action"))
        #expect(message.contains("continue"))
        #expect(message.contains(Effect.delete.spoken))
    }
}
