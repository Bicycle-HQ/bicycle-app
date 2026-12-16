import Base
import Foundation
import Observation
import VoiceTurn

/// Runs a confirmed `WorkflowPlan`. Each agent step is its own task and session; a step starts once every forward
/// edge into it is settled and at least one was taken. State is in memory: one workflow at a time, lost on restart.
@MainActor
@Observable
package final class WorkflowRunner: RunEventObserver {
    package struct StepState: Equatable {
        package enum Status: String, Equatable {
            /// Not started in this round.
            case waiting
            case running
            case asking
            case done
            case failed
            /// No edge into it was taken, or the person chose Skip.
            case skipped
        }

        package var status: Status = .waiting
        /// Nil until its first run starts.
        package var taskID: UUID?
        package var runID: UUID?
        /// How many times it has started; its round.
        package var runs = 0
        /// The agent's `detail`, or the person's answer.
        package var output: String?
        package var verdict: WorkflowVerdict?
        /// "no verdict found" when a deciding step gave none and was read as revise.
        package var note: String?
    }

    package enum Outcome: Equatable {
        case completed
        case approved(round: Int)
        case capReached(round: Int)
        case stopped
        case stepFailed(step: String, reason: String)

        package func sentence(name: String) -> String {
            let workflow = name.isEmpty ? "The workflow" : "The workflow \(name)"
            switch self {
            case .completed: return "\(workflow) finished."
            case let .approved(round): return "\(workflow) was approved at round \(round)."
            case let .capReached(round): return "\(workflow) reached its cap of \(round) rounds without approval."
            case .stopped: return "\(workflow) was stopped."
            case let .stepFailed(step, _): return "\(workflow) stopped: step \(step) failed."
            }
        }

        package var trace: String {
            switch self {
            case .completed: "completed"
            case let .approved(round): "approved round=\(round)"
            case let .capReached(round): "cap-reached round=\(round)"
            case .stopped: "stopped"
            case let .stepFailed(step, _): "step-failed step=\(step)"
            }
        }
    }

    package struct Input: Equatable {
        package let stepName: String
        package let detail: String
    }

    package struct Question: Identifiable, Equatable {
        package let id: UUID
        package let stepID: String
        package let stepName: String
        package let question: String
        package let inputs: [Input]
        /// The sheet offers Approve and Revise.
        package let decides: Bool
    }

    package struct Failure: Identifiable, Equatable {
        package let id: UUID
        package let stepID: String
        package let stepName: String
        package let reason: String

        package var prompt: StepFailurePrompt {
            StepFailurePrompt(
                id: id, source: .workflow, title: "Step \(stepName) failed: \(reason)",
                skipNote: "Skip goes on without this step's output.",
                trace: "workflow failure shown: step=\(stepID) task=\(id.uuidString.lowercased())")
        }
    }

    @ObservationIgnored private let manager: SessionManager
    @ObservationIgnored private let launcher: DispatchLauncher

    /// The workflow running now, or the last one to end.
    public private(set) var plan: WorkflowPlan?
    public private(set) var workflowID: UUID?
    public private(set) var steps: [String: StepState] = [:]
    /// Per loop edge index in `plan.edges`: the round it is on, from 1.
    public private(set) var rounds: [Int: Int] = [:]
    public private(set) var outcome: Outcome?
    /// Oldest first.
    public private(set) var questions: [Question] = []
    package var question: Question? { questions.first }
    /// Oldest first.
    package var failure: Failure? { failed.first }
    private var failed: [Failure] = []
    package var isRunning: Bool { plan != nil && outcome == nil }

    @ObservationIgnored private var session: AgentSession?
    @ObservationIgnored package private(set) var boardID: UUID?
    @ObservationIgnored private var lane: TurnLane = .spoken
    /// Per forward edge index: taken or not this round; absent until its source finishes.
    @ObservationIgnored private var settled: [Int: Bool] = [:]
    @ObservationIgnored private var taskSteps: [UUID: String] = [:]
    /// So Retry sends it again.
    @ObservationIgnored private var lastMessage: [String: String] = [:]
    /// Steps whose running run a loop restarted; its result is dropped and the step runs again.
    @ObservationIgnored private var stale: Set<String> = []
    @ObservationIgnored private var approvedRound: Int?
    /// The last loop approved, or the one that reached its cap.
    @ObservationIgnored private var endingLoop: Int?
    /// Per step id: the steps whose output it was given, so its island hangs off theirs.
    @ObservationIgnored private var sources: [String: [String]] = [:]
    @ObservationIgnored package private(set) var finishOrder: [String] = []

    /// `spoken` false: say the held line now. Nil: a removed board, which says nothing.
    @ObservationIgnored package var onEnd: ((_ workflowID: UUID, _ spoken: Bool?) -> Void)?

    package init(manager: SessionManager, launcher: DispatchLauncher) {
        self.manager = manager
        self.launcher = launcher
        manager.workflowRunner = self
    }

    // MARK: - Starting

    /// Returns what stopped it from starting; empty when it started.
    @discardableResult
    package func start(plan: WorkflowPlan, session: AgentSession, lane: TurnLane = .spoken) -> [String] {
        var problems = plan.validate()
        if isRunning { problems.append("A workflow is already running. Stop it before starting another.") }
        guard problems.isEmpty else {
            Trace.line("workflow not started name=\(plan.name) problems=\(problems.count)")
            return problems
        }
        self.plan = plan
        workflowID = UUID()
        self.session = session
        boardID = manager.boards.first { $0.sessionID == session.sessionID }?.id
        self.lane = lane
        steps = Dictionary(uniqueKeysWithValues: plan.steps.map { ($0.id, StepState()) })
        rounds = Dictionary(uniqueKeysWithValues: plan.loopEdges.map { ($0.index, 1) })
        outcome = nil
        questions = []
        failed = []
        settled = [:]
        taskSteps = [:]
        lastMessage = [:]
        approvedRound = nil
        endingLoop = nil
        stale = []
        sources = [:]
        finishOrder = []
        trace("start steps=\(plan.steps.count) edges=\(plan.edges.count)")
        for entry in plan.entrySteps { run(entry.id, from: []) }
        return []
    }

    // MARK: - Messages

    /// Its place in the workflow, its instruction, each predecessor's full output, and the verdict line if it decides an edge.
    package nonisolated static func firstBrief(step: WorkflowStep, workflow: String, inputs: [Input],
                                               decides: Bool) -> String {
        // A read-only step is told so; its run is read-only too (`launch`).
        let access = step.readOnly ? " Read only: change no file, make no commit and install nothing."
            : " you may edit files."
        var parts = ["You are step \"\(step.name)\" of the workflow \"\(workflow)\". Work in the board's folder;"
                     + access, step.instruction]
        if !inputs.isEmpty { parts.append(inputSection(inputs)) }
        if decides { parts.append(verdictInstruction) }
        return parts.joined(separator: "\n\n")
    }

    package nonisolated static func nextMessage(step: WorkflowStep, round: Int, inputs: [Input],
                                                decides: Bool) -> String {
        var parts = ["Round \(round) of step \"\(step.name)\". Do your step again with the new input below,"
                     + " building on what you made before."]
        if !inputs.isEmpty { parts.append(inputSection(inputs)) }
        parts.append("Your step: " + step.instruction)
        if decides { parts.append(verdictInstruction) }
        return parts.joined(separator: "\n\n")
    }

    package nonisolated static let verdictInstruction =
        "End your answer's detail with exactly one line: VERDICT: approve or VERDICT: revise."
            + " If your output has a verdict field, set it to the same word."

    private nonisolated static func inputSection(_ inputs: [Input]) -> String {
        "Input from the steps before yours:\n\n" + inputs.map { "## \($0.stepName)\n\($0.detail)" }
            .joined(separator: "\n\n")
    }

    // MARK: - Run events

    /// Every step's line is held until the workflow ends. Read before the runner hears the answer
    /// (`IslandOutcomeHandler` observes runs first).
    package func heldLineKey(after run: WorkRun) -> UUID? {
        guard isRunning, run.purpose == .person, taskSteps[run.taskID] != nil else { return nil }
        return workflowID
    }

    package func runEvent(_ event: RunEvent) {
        switch event {
        case let .started(run):
            guard let stepID = stepID(for: run) else { return }
            steps[stepID]?.runID = run.id
        case let .answered(run, answer):
            guard let stepID = stepID(for: run), steps[stepID]?.status == .running else { return }
            if dropStale(stepID) { return }
            let verdict = WorkflowVerdict.parse(structured: answer.verdict, detail: answer.detail)
            finished(stepID, output: answer.detail, verdict: verdict)
        case let .failed(run, reason):
            guard let stepID = stepID(for: run), let step = plan?.step(stepID),
                  steps[stepID]?.status == .running else { return }
            if dropStale(stepID) { return }
            steps[stepID]?.status = .failed
            failed.removeAll { $0.id == run.taskID }
            failed.append(Failure(id: run.taskID, stepID: stepID, stepName: step.name, reason: reason))
            trace("step=\(stepID) failed")
        case let .cancelled(run):
            // A reroute leaves the task open; only the person's cancel stops the workflow.
            guard let stepID = stepID(for: run),
                  manager.lookups.tasks.first(where: { $0.id == run.taskID })?.isOpen != true else { return }
            trace("step=\(stepID) cancelled")
            end(.stopped)
        case .agent:
            break
        }
    }

    /// The board was deleted or cleared (`SessionManager.stopLiveWork`).
    package func endWorkflows(onBoard boardID: UUID) {
        guard isRunning, self.boardID == boardID else { return }
        trace("ended: board stopped")
        end(.stopped, spoken: nil)
    }

    // MARK: - The person

    /// A typed answer is read for a verdict: "yes", "approve" and the like approve; anything else revises.
    package func answer(_ text: String, verdict: WorkflowVerdict? = nil) {
        guard let question = questions.first else { return }
        questions.removeFirst()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = trimmed.isEmpty ? (verdict?.rawValue ?? "") : trimmed
        let verdict = verdict ?? WorkflowVerdict.fromPersonAnswer(output)
        trace("step=\(question.stepID) answered by the person")
        // An entry step passes the saved workflow's input on with the answer.
        var passed = output
        if let given = question.inputs.first(where: { $0.stepName == Self.runInputName }) {
            passed = output + "\n\n" + Self.runInputName + ":\n" + given.detail
        }
        finished(question.stepID, output: passed, verdict: verdict)
    }

    package nonisolated static let runInputName = "What the workflow was run on"

    // MARK: - Failure sheet

    /// A step's first run starts a fresh session, because its session may never have existed.
    package func retry() {
        guard let failure = takeFailure(), let state = steps[failure.stepID],
              let message = lastMessage[failure.stepID] else { return }
        let fresh = state.runs <= 1
        guard let run = manager.lookups.continueTask(failure.id, with: message, fresh: fresh) else {
            trace("step=\(failure.stepID) retry not started")
            end(.stepFailed(step: failure.stepName, reason: failure.reason))
            return
        }
        steps[failure.stepID]?.status = .running
        steps[failure.stepID]?.runID = run.id
        trace("step=\(failure.stepID) retry fresh=\(fresh) run=\(run.id.uuidString.lowercased())")
    }

    /// Plain edges are taken; conditional edges and loops are not.
    package func skip() {
        guard let failure = takeFailure() else { return }
        trace("step=\(failure.stepID) skipped")
        finished(failure.stepID, output: nil, verdict: nil, skipped: true)
    }

    /// Steps still running finish on their own.
    package func stop() {
        guard let failure = takeFailure() else { return }
        trace("step=\(failure.stepID) stop")
        end(.stopped)
    }

    package func stopWorkflow() {
        guard isRunning else { return }
        end(.stopped)
    }

    /// Only when no agent step's line was held. A stop says nothing more.
    package func announceEnding() {
        guard let outcome, let plan else { return }
        if case .stopped = outcome { return }
        trace("ending said with no held step line")
        launcher.host?.speakAside(for: session, lane: lane, as: .announcement(.waitForPause),
                                  outcome.sentence(name: plan.name))
    }

    /// True when the run was stale; the step runs again when this round's edges settle.
    private func dropStale(_ stepID: String) -> Bool {
        guard stale.remove(stepID) != nil else { return false }
        steps[stepID]?.status = .waiting
        trace("step=\(stepID) stale run ended; waiting for this round")
        advance()
        return true
    }

    private func takeFailure() -> Failure? {
        failed.isEmpty ? nil : failed.removeFirst()
    }

    // MARK: - Islands

    /// The first source island is the parent. Nil when no predecessor has an island yet.
    package func stepIsland(for run: WorkRun) -> (title: String, parents: [String], label: String)? {
        guard let stepID = stepID(for: run), let plan, let step = plan.step(stepID) else { return nil }
        let title = stepTitle(stepID, model: run.model) ?? step.name
        let predecessors = (sources[stepID] ?? []).filter { steps[$0]?.runID != nil }
        let parents = predecessors.compactMap { steps[$0]?.runID }.map { "working-\($0.uuidString.lowercased())" }
        let names = predecessors.compactMap { plan.step($0)?.name }
        let label = names.isEmpty ? step.name : names.joined(separator: " + ") + " → " + step.name
        return (title, parents, label)
    }

    /// "Review · sol · round 2 · approve"; the round only inside a loop.
    package func stepTitle(_ stepID: String, model: String?) -> String? {
        guard let plan, let step = plan.step(stepID) else { return nil }
        var parts = [step.name]
        if let model, !model.isEmpty { parts.append(Self.shortModel(model)) }
        if let state = steps[stepID] {
            if isInLoop(stepID) { parts.append("round \(max(state.runs, 1))") }
            if let verdict = state.verdict {
                parts.append(state.note == nil ? verdict.rawValue : "\(verdict.rawValue) (no verdict found)")
            }
        }
        return parts.joined(separator: " · ")
    }

    /// It lies between some loop's target and its source.
    package func isInLoop(_ stepID: String) -> Bool {
        guard let plan else { return false }
        return plan.loopEdges.contains { _, edge in
            plan.downstream(of: edge.to).contains(stepID) && plan.downstream(of: stepID).contains(edge.from)
        }
    }

    /// Approved or capped: the ending loop's steps in plan order, then later finished steps. Otherwise the last
    /// finished step's output and every other finished sink's, in finish order.
    package var finalOutputs: [Input] {
        guard let plan, let last = finishOrder.last else { return [] }
        switch outcome {
        case .approved, .capReached:
            if let endingLoop, plan.edges.indices.contains(endingLoop) {
                let loop = plan.edges[endingLoop]
                let body = Self.body(of: loop, in: plan)
                let picked = plan.steps.filter { body.contains($0.id) }.map(\.id)
                let afterLoop = plan.downstream(of: loop.from).subtracting(body)
                let after = finishOrder.filter { afterLoop.contains($0) && steps[$0]?.status == .done }
                let outputs = (picked + after).compactMap { input(of: $0) }
                if !outputs.isEmpty { return outputs }
            }
        default:
            break
        }
        let ends = Set(plan.steps.map(\.id)).subtracting(plan.forwardEdges.map(\.edge.from))
        let picked = finishOrder.filter { $0 == last || (ends.contains($0) && ends.contains(last)) }
        return picked.compactMap { input(of: $0) }
    }

    /// Else the last step in plan order that started a run.
    package var lastStepIslandID: String? {
        let started = finishOrder.reversed() + (plan?.steps.map(\.id).reversed() ?? [])
        return started.lazy.compactMap { self.steps[$0]?.runID }.first
            .map { "working-\($0.uuidString.lowercased())" }
    }

    /// `claude-opus-5` → `opus`, `gpt-5.6-sol` → `sol`: the catalog's tier, else the id's last word with a letter.
    package nonisolated static func shortModel(_ id: String) -> String {
        if let tier = BackgroundModelCatalog.model(id: id)?.tier { return tier.rawValue }
        let words = id.split(separator: "-").map(String.init).filter { $0.contains(where: \.isLetter) }
        return words.last ?? id
    }

    // MARK: - The graph

    private func stepID(for run: WorkRun) -> String? {
        guard isRunning, run.purpose == .person else { return nil }
        return taskSteps[run.taskID]
    }

    private func run(_ stepID: String, from predecessors: [String]) {
        guard let plan, let step = plan.step(stepID), var state = steps[stepID] else { return }
        sources[stepID] = predecessors
        let inputs = predecessors.compactMap { input(of: $0) }
        state.runs += 1
        state.verdict = nil
        state.note = nil
        let decides = plan.needsVerdict(stepID)
        switch step.kind {
        case let .person(question):
            state.status = .asking
            steps[stepID] = state
            // A person entry step is shown what a saved workflow was run on (`WorkflowPlan.withInput`).
            var shown = inputs
            if predecessors.isEmpty, let given = plan.input, !given.isEmpty {
                shown = [Input(stepName: Self.runInputName, detail: given)]
            }
            ask(step, question: question, inputs: shown, decides: decides)
        case let .agent(route):
            state.status = .running
            if let taskID = state.taskID {
                // Canvas-owned tasks take no refinements, so this is normally empty.
                var message = Self.nextMessage(step: step, round: state.runs, inputs: inputs, decides: decides)
                let waiting = manager.lookups.waitingRequests(of: taskID)
                if !waiting.isEmpty {
                    message += "\n\nThe person's feedback: " + waiting.joined(separator: "\n")
                }
                lastMessage[stepID] = message
                steps[stepID] = state
                guard let run = manager.lookups.continueTask(taskID, with: message) else {
                    trace("step=\(stepID) round=\(state.runs) not started")
                    end(.stepFailed(step: step.name, reason: "its next round could not start"))
                    return
                }
                steps[stepID]?.runID = run.id
                trace("step=\(stepID) round=\(state.runs) continued run=\(run.id.uuidString.lowercased())")
            } else {
                let taskID = UUID()
                state.taskID = taskID
                taskSteps[taskID] = stepID
                // Canvas drives this task: the person's follow-ups do not reach it, and the parallel cap does not apply.
                manager.lookups.markCanvasOwned(taskID)
                steps[stepID] = state
                let brief = Self.firstBrief(step: step, workflow: plan.name, inputs: inputs, decides: decides)
                lastMessage[stepID] = brief
                launch(step, route: route, taskID: taskID, brief: brief)
            }
        }
    }

    /// Linked to predecessors by `stepIsland(for:)`, not `originIslandID`, whose answer would amend that island.
    private func launch(_ step: WorkflowStep, route: BackgroundRouteRequest, taskID: UUID, brief: String) {
        guard let session, let host = launcher.host else {
            trace("step=\(step.id) not launched: no board session")
            end(.stepFailed(step: step.name, reason: "it could not be launched"))
            return
        }
        let verb = route.resolvedHarness?.lookupVerb
            ?? manager.lookupVerb(forSessionID: session.sessionID)
            ?? HarnessRegistry.current.defaultID
        let pending = PendingDispatchBrief(workflowStep: "\(plan?.name ?? "Workflow"): \(step.name)", job: brief,
                                           taskID: taskID, lane: lane, readOnly: step.readOnly)
        trace("step=\(step.id) launch task=\(taskID.uuidString.lowercased()) verb=\(verb.rawValue)"
              + " model=\(route.model?.id ?? "jev") effort=\(route.effort?.rawValue ?? "jev")")
        let workflow = workflowID
        let board = boardID
        let stepID = step.id
        launcher.resolveLookupDispatch(
            session: session, pending: pending, verb: verb,
            fallback: BackgroundRoutePlan.saved(host.settings.dispatchDefaults(for: verb), keeping: route, verb: verb),
            request: route,
            stillWanted: { [weak self] in
                guard let self else { return false }
                let wanted = self.isRunning && self.workflowID == workflow
                    && self.steps[stepID]?.taskID == taskID
                    && (board == nil || self.manager.boards.contains { $0.id == board })
                if !wanted { self.trace("step=\(stepID) launch dropped: workflow ended or board gone") }
                return wanted
            })
    }

    private func ask(_ step: WorkflowStep, question: String, inputs: [Input], decides: Bool) {
        questions.append(Question(id: UUID(), stepID: step.id, stepName: step.name, question: question,
                                  inputs: inputs, decides: decides))
        trace("step=\(step.id) asking the person")
        launcher.host?.speakAside(for: session, lane: lane, as: .announcement(.waitForPause),
                                  Decide.Line.workflowStepAsks(step.name, question: question))
    }

    /// A loop out of it that is taken runs its target again; otherwise its forward edges settle.
    private func finished(_ stepID: String, output: String?, verdict: WorkflowVerdict?, skipped: Bool = false) {
        guard let plan, isRunning, var state = steps[stepID] else { return }
        let decides = plan.needsVerdict(stepID)
        var verdict = verdict
        if decides, !skipped, verdict == nil {
            verdict = .revise
            state.note = "no verdict found"
        }
        state.status = skipped ? .skipped : .done
        state.output = output
        state.verdict = skipped ? nil : verdict
        steps[stepID] = state
        if !skipped {
            finishOrder.removeAll { $0 == stepID }
            finishOrder.append(stepID)
        }
        trace("step=\(stepID) \(skipped ? "skipped" : "done") verdict=\(verdict?.rawValue ?? "none")"
              + (state.note.map { " note=\($0)" } ?? ""))

        if !skipped {
            for (index, edge) in plan.loopEdges where edge.from == stepID {
                let round = rounds[index] ?? 1
                guard edge.isTaken(by: verdict) else {
                    if verdict == .approve {
                        approvedRound = round
                        endingLoop = index
                    }
                    continue
                }
                guard round < (edge.cap ?? 0) else {
                    endingLoop = index
                    end(.capReached(round: round))
                    return
                }
                rounds[index] = round + 1
                reenter(edge.to, from: stepID, loop: index, round: round + 1)
                return
            }
        }
        for (index, edge) in plan.forwardEdges where edge.from == stepID {
            settled[index] = skipped ? edge.kind == .next : edge.isTaken(by: verdict)
        }
        advance()
    }

    /// Nested loops restart at round 1; enclosing or overlapping loops keep their round, so an inner retry never
    /// resets an outer count past its cap. Running steps go stale; asking or failed ones are withdrawn.
    private func reenter(_ target: String, from source: String, loop: Int, round: Int) {
        guard let plan else { return }
        let again = plan.downstream(of: target)
        let restarted = Self.body(of: plan.edges[loop], in: plan)
        for (index, edge) in plan.loopEdges where index != loop {
            let body = Self.body(of: edge, in: plan)
            if body.isStrictSubset(of: restarted) { rounds[index] = 1 }
        }
        for id in again where id != target {
            switch steps[id]?.status {
            case .running:
                stale.insert(id)
            case .asking:
                questions.removeAll { $0.stepID == id }
                steps[id]?.status = .waiting
            case .failed:
                failed.removeAll { $0.stepID == id }
                steps[id]?.status = .waiting
            case .waiting, .done, .skipped:
                steps[id]?.status = .waiting
            case nil:
                break
            }
        }
        for (index, edge) in plan.forwardEdges where again.contains(edge.from) {
            settled[index] = nil
        }
        trace("loop \(source)->\(target) round=\(round)")
        run(target, from: [source])
    }

    private nonisolated static func body(of loop: WorkflowEdge, in plan: WorkflowPlan) -> Set<String> {
        plan.downstream(of: loop.to).filter { plan.downstream(of: $0).contains(loop.from) }
    }

    /// Ends the workflow when nothing is left running, asking or failed.
    private func advance() {
        guard let plan, isRunning else { return }
        var changed = true
        while changed, isRunning {
            changed = false
            for step in plan.steps where steps[step.id]?.status == .waiting {
                let incoming = plan.forwardEdges.filter { $0.edge.to == step.id }
                guard !incoming.isEmpty, incoming.allSatisfy({ settled[$0.index] != nil }) else { continue }
                let taken = incoming.filter { settled[$0.index] == true }
                if taken.isEmpty {
                    steps[step.id]?.status = .skipped
                    for (index, edge) in plan.forwardEdges where edge.from == step.id { settled[index] = false }
                    trace("step=\(step.id) skipped: no edge into it was taken")
                } else {
                    run(step.id, from: taken.map(\.edge.from))
                }
                changed = true
            }
        }
        guard isRunning else { return }
        let busy = steps.values.contains { [.running, .asking, .failed].contains($0.status) }
        if !busy { end(approvedRound.map { .approved(round: $0) } ?? .completed) }
    }

    private func input(of stepID: String) -> Input? {
        guard let step = plan?.step(stepID), let output = steps[stepID]?.output else { return nil }
        return Input(stepName: step.name, detail: output)
    }

    /// Steps still running are left to finish; nothing listens to them.
    private func end(_ outcome: Outcome, spoken: Bool? = false) {
        guard let workflowID, self.outcome == nil else { return }
        self.outcome = outcome
        failed = []
        questions = []
        trace("ended \(outcome.trace)")
        onEnd?(workflowID, spoken)
    }

    private func trace(_ what: String) {
        Trace.line("workflow id=\(workflowID?.uuidString.lowercased() ?? "none") name=\(plan?.name ?? "") \(what)")
    }
}
