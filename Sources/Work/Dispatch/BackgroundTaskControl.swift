import Base
import Runtime
import Foundation

/// The voice's controls over background work already asked for: stop, reroute and `recall` fallback.
@MainActor
package final class BackgroundTaskControl {
    package weak var host: (any DispatchLaunchHost)?
    private let manager: SessionManager
    private let service: DispatchService
    private let launcher: DispatchLauncher

    /// "The first one" resolves only against this list, so a task started meanwhile never becomes the target.
    private var pendingBackgroundTaskCancellation: (
        sessionID: String, candidateIDs: [UUID], operationID: UUID
    )?

    /// `recall` runs cancelled because the index answered first; their cancel is not announced.
    private var quietlyCancelledRuns: Set<UUID> = []
    /// Runs stopped by a spoken cancel; their end is logged but not spoken again.
    private var spokenCancelRuns: Set<UUID> = []

    package init(manager: SessionManager, service: DispatchService, launcher: DispatchLauncher) {
        self.manager = manager
        self.service = service
        self.launcher = launcher
    }

    private var pendingLookupDispatch: (
        session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb
    )? {
        get { service.pending }
        set { service.pending = newValue }
    }

    package func takeQuietCancel(_ runID: UUID) -> Bool {
        quietlyCancelledRuns.remove(runID) != nil
    }

    package func takeSpokenCancel(_ runID: UUID) -> Bool {
        spokenCancelRuns.remove(runID) != nil
    }

    // MARK: - Recall

    /// No sheet: Canvas has already said it is looking it up.
    package func recall(_ question: String, from session: AgentSession) -> UUID? {
        guard let host, let boardID = manager.conversationScope(for: session).boardID else { return nil }
        var turn = BoardJob.Turn()
        turn.said = question
        var job = BoardJob(boardID: boardID, words: [question], lane: host.lineLane ?? .spoken, turn: turn)
        job.helper = true
        guard let run = manager.run(job) else { return nil }
        Trace.line("recall fallback sent to the background agent run=\(run.id.uuidString.prefix(8))")
        return run.id
    }

    package func cancelRecall(_ runID: UUID) -> Bool {
        guard let run = manager.lookups.runs.first(where: { $0.id == runID }),
              !run.state.isTerminal else { return false }
        quietlyCancelledRuns.insert(runID)
        manager.lookups.cancel(runID)
        return true
    }

    // MARK: - Stop

    /// A stop never crosses sessions, and an unclear match asks instead of cancelling the newest task.
    /// `quietTurn`: the model said nothing this turn, so the receipt is spoken here.
    package func cancelBackgroundTask(named target: String, in session: AgentSession,
                                      quietTurn: Bool = false,
                                      operationID incomingOperationID: UUID? = nil) {
        let pending = pendingBackgroundTaskCancellation?.sessionID == session.sessionID
            ? pendingBackgroundTaskCancellation : nil
        let operationID = pending?.operationID ?? incomingOperationID ?? UUID()
        let active = activeBackgroundRuns(in: session)
        guard !active.isEmpty else {
            pendingBackgroundTaskCancellation = nil
            Trace.line("background cancel op=\(operationID) outcome=no-active-task")
            host?.speakAside(for: session, lane: nil, as: .aside, "There isn't a background task running here.")
            return
        }

        let normalized = target.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized == "all" || normalized.contains("all task") || normalized.contains("everything") {
            active.forEach {
                spokenCancelRuns.insert($0.id)
                manager.lookups.send(.cancel(by: WorkTask.person), to: $0.taskID)
            }
            pendingBackgroundTaskCancellation = nil
            Trace.line("background cancel op=\(operationID) outcome=all-stopped"
                       + " old=\(active.map { $0.id.uuidString }.joined(separator: ","))")
            if quietTurn { host?.speakAside(for: session, lane: nil, as: .aside, "Stopped all \(active.count) background tasks.") }
            return
        }

        // Resolve against the named candidates only, so a task started meanwhile cannot match.
        let candidates: [WorkRun]
        if let pending = pendingBackgroundTaskCancellation,
           pending.sessionID == session.sessionID {
            let ids = Set(pending.candidateIDs)
            candidates = active.filter { ids.contains($0.id) }
        } else {
            candidates = active
        }
        let tasks = candidates.map(backgroundTaskDescriptor)

        switch BackgroundTaskTargetResolver.resolve(target, among: tasks) {
        case let .one(match):
            pendingBackgroundTaskCancellation = nil
            spokenCancelRuns.insert(match.id)
            if let run = active.first(where: { $0.id == match.id }) {
                manager.lookups.send(.cancel(by: WorkTask.person), to: run.taskID)
            } else {
                manager.lookups.cancel(match.id, byUser: true)
            }
            Trace.line("background cancel op=\(operationID) outcome=stopped old=\(match.id)")
            if quietTurn {
                let label = active.first { $0.id == match.id }.flatMap { manager.taskLabel(forRun: $0) }
                host?.speakAside(for: session, lane: nil, as: .aside, Self.stoppedLine(brief: match.brief, label: label))
            }
        case .none:
            // Keep the clarification list live so an amended answer cannot broaden the scope.
            Trace.line("background cancel op=\(operationID) outcome=target-unmatched")
            host?.speakAside(for: session, lane: nil, as: .aside, "I couldn't find an active background task matching that.")
        case let .ambiguous(matches):
            pendingBackgroundTaskCancellation = (session.sessionID, matches.map(\.id), operationID)
            let choices = matches.prefix(3).enumerated().map { index, task in
                "\(index + 1), \(task.clarificationLabel)"
            }.joined(separator: "; ")
            Trace.line("background cancel op=\(operationID) outcome=needs-target"
                       + " candidates=\(matches.map { $0.id.uuidString }.joined(separator: ","))")
            host?.speakAside(for: session, lane: nil, as: .aside, "I found more than one task. Which should I stop: \(choices)?")
        }
    }

    /// Newest first; shared by stop and reroute so "which task" means one list.
    private func activeBackgroundRuns(in session: AgentSession) -> [WorkRun] {
        manager.lookups.runs(inScopeOf: session.sessionID)
            .filter { !$0.state.isTerminal }
            .sorted {
                if $0.startedAt != $1.startedAt { return $0.startedAt > $1.startedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    /// `nonisolated` so `SimCheck` records the app's own sentence.
    package nonisolated static func stoppedLine(brief: String, label: String? = nil) -> String {
        if let label, !label.isEmpty { return "Stopped: \(label)." }
        return "Stopped: \(brief.prefix(60))."
    }

    // MARK: - Reroute

    /// Changes a running task's route; nothing is cancelled until the new route is dispatchable.
    /// The brief comes from the run, never from the sentence; Decide names the task and route (`TurnRecord.Run`).
    package func rerouteBackgroundTask(task: UUID?,
                                       to route: BackgroundRoutePreference,
                                       in session: AgentSession,
                                       operationID incomingOperationID: UUID? = nil) {
        guard let host else { return }
        if pendingBackgroundTaskCancellation?.sessionID == session.sessionID {
            pendingBackgroundTaskCancellation = nil
        }
        let route = BackgroundRoutePreference(
            harness: route.harness,
            model: route.model.map(host.preferredBackgroundModel(for:)),
            effort: route.effort)
        let operationID = incomingOperationID ?? UUID()
        guard !route.isEmpty else {
            // No route named: ask rather than resend to the same route.
            host.speakAside(for: session, lane: nil, as: .aside, "I didn't catch which agent or model to move that to. Which should I use?")
            return
        }

        // A brief held over a route question is answered first; nothing is running for it.
        if let held = service.heldRouteQuestion, held.sessionID == session.sessionID,
           let (heldSession, pending, _) = pendingLookupDispatch,
           pending.operationID == held.operationID {
            launcher.completeHeldDispatch(session: heldSession, pending: pending, route: route)
            return
        }

        // With nothing running, the route applies to the latest task, finished or not.
        let active = activeBackgroundRuns(in: session)
        let candidates = active.isEmpty ? [launcher.latestBackgroundRun(in: session)].compactMap { $0 } : active
        Trace.line("background reroute op=\(operationID) resolution=requested"
                   + " task=\(task.map { String($0.uuidString.prefix(8)) } ?? "recent")"
                   + " harness=\(route.harness?.rawValue ?? "unspecified")"
                   + " model=\(route.model == nil ? "unspecified" : route.model.flatMap { BackgroundModelCatalog.model(id: $0)?.id } ?? "unresolved")"
                   + " effort=\(route.effort?.rawValue ?? "unspecified")"
                   + " candidates=\(candidates.map { $0.id.uuidString }.joined(separator: ","))")
        // Newest first, so a task with several runs moves its latest.
        guard let run = task.map({ id in candidates.first { $0.taskID == id } }) ?? candidates.first else {
            Trace.line("background reroute op=\(operationID) outcome=\(candidates.isEmpty ? "no-task" : "target-finished") old=nil new=nil")
            host.speakAside(for: session, lane: nil, as: .aside, candidates.isEmpty
                             ? "There isn't a background task here to send elsewhere."
                             : "That task is no longer running. Please say the task and route again.")
            return
        }
        Trace.line("background reroute op=\(operationID) resolution=\(active.isEmpty ? "latest" : "named") old=\(run.id) new=nil")
        move(run: run, to: route, in: session, operationID: operationID)
    }

    private func backgroundTaskDescriptor(_ run: WorkRun) -> BackgroundTaskTargetResolver.Task {
        BackgroundTaskTargetResolver.Task(
            id: run.id,
            brief: run.requestBrief,
            harness: run.verb, model: run.model, reasoning: run.reasoningEffort
        )
    }

    /// A running task is cancelled only after its replacement exists.
    private func move(run: WorkRun, to route: BackgroundRoutePreference,
                      in session: AgentSession, operationID: UUID) {
        guard let host else { return }
        let savedLane = host.lineLane
        host.lineLane = run.lane
        defer { host.lineLane = savedLane }
        let verb = BackgroundRoutePlan.verb(
            preference: route,
            board: manager.lookupVerb(forSessionID: session.sessionID),
            tool: run.verb)
        switch BackgroundRoutePlan.plan(preference: route, verb: verb, facts: service.launchFacts) {
        case let .clarify(question):
            // The task is still running; refuse before cancelling.
            Trace.line("background reroute op=\(operationID) outcome=needs-route old=\(run.id) new=nil")
            host.speakAside(for: session, lane: nil, as: .aside, question)
        case let .send(request):
            let named = request
            if verb == run.verb,
               named.model.map({ $0.id == run.model }) ?? true,
               named.effort.map({ $0 == run.reasoningEffort }) ?? true {
                Trace.line("background reroute op=\(operationID) outcome=unchanged old=\(run.id) new=nil")
                host.speakAside(for: session, lane: nil, as: .aside, run.state.isTerminal
                                 ? "That one already ran there."
                                 : "That's already where it's running.")
                return
            }
            pendingBackgroundTaskCancellation = nil
            var pending = PendingDispatchBrief(rerouting: run, operationID: operationID)
            pending.lane = run.lane
            pendingLookupDispatch = (session, pending, verb)
            Trace.line("background task reroute requested: from=\(run.verb.rawValue)/\(run.model ?? "inherit")"
                       + " to=\(verb.rawValue)/\(named.model?.id ?? "jev")")
            if let selected = named.model {
                let fallback = host.settings.dispatchDefaults(for: verb)
                let choice = DispatchChoice(
                    model: selected.id, effort: named.effort ?? .modelDefault,
                    permissionMode: fallback.permissionMode, codexSandbox: fallback.codexSandbox)
                pendingLookupDispatch = nil
                launcher.startLookupDispatch(session: session, pending: pending, verb: verb,
                                             choice: choice, source: "spoken model", moving: true,
                                             replacingRun: run, requestedRoute: named)
            } else {
                launcher.resolveLookupDispatch(
                    session: session, pending: pending, verb: verb,
                    fallback: host.settings.dispatchDefaults(for: verb),
                    request: named,
                    pendingOperationID: pending.operationID,
                    moving: true,
                    replacingRun: run,
                    requestedRoute: named
                )
            }
        }
    }
}
