import Base
import Runtime
import KnowledgeBase
import Foundation

@MainActor
package protocol AsideSpeaker: AnyObject {
    func speakAside(for session: AgentSession?, lane: TurnLane?, as kind: SpeechKind, _ line: String)
}

@MainActor
package protocol DispatchLaunchHost: AsideSpeaker {
    var settings: VoiceTuningSettings { get }
    var lineLane: TurnLane? { get set }
    func recordTransfer(lane: DebugLineLane, source: String, destination: String, fields: [(String, String)])
    func preferredBackgroundModel(for familyID: String) -> String
    func resolveBackgroundRoute(brief: String, verb: LookupVerb, fallback: DispatchChoice,
                                request: BackgroundRouteRequest, cwd: String) async
        -> (choice: DispatchChoice, source: String)
    /// The voice model words the hand-off of a just-started lookup; falls back to `HandOffLine.neutralLine`.
    func speakVoiceHandOff(for session: AgentSession, lane: TurnLane?, op: UUID, runID: UUID, brief: String)
}

package extension DispatchLaunchHost {
    func speakVoiceHandOff(for session: AgentSession, lane: TurnLane?, op: UUID, runID: UUID, brief: String) {
        speakAside(for: session, lane: lane, as: .aside, HandOffLine.neutralLine(briefs: [brief]))
    }
}

@MainActor
package final class DispatchLauncher {
    package weak var host: (any DispatchLaunchHost)?
    private let manager: SessionManager
    private let service: DispatchService

    /// Rerouted runs and their new route's name, so history says "rerouted" and the model does not cancel again.
    private var reroutedRunDestinations: [UUID: String] = [:]

    package weak var iterationLoop: IterationLoop?

    package init(manager: SessionManager, service: DispatchService) {
        self.manager = manager
        self.service = service
    }

    private var pendingLookupDispatch: (
        session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb
    )? {
        get { service.pending }
        set { service.pending = newValue }
    }

    private var isShowingDispatchOptions: Bool {
        get { service.isShowingOptions }
        set { service.isShowingOptions = newValue }
    }

    private var heldRouteQuestion: (sessionID: String, operationID: UUID)? {
        get { service.heldRouteQuestion }
        set { service.heldRouteQuestion = newValue }
    }

    package func takeReroutedDestination(_ runID: UUID) -> String? {
        reroutedRunDestinations.removeValue(forKey: runID)
    }

    /// The `choice:` governs this run only. The pending check stops one spoken question dispatching twice.
    package func confirmLookupDispatch(choice: DispatchChoice, operationID: UUID? = nil) {
        guard let (session, pending, verb) = pendingLookupDispatch else {
            Trace.line("lookup dispatch confirm but no pending dispatch")
            return
        }
        guard operationID == nil || operationID == pending.operationID else {
            Trace.line("lookup dispatch ignored stale confirmation")
            return
        }
        pendingLookupDispatch = nil
        isShowingDispatchOptions = false
        // A typed brief leaves the box only here, so cancelling the sheet keeps it.
        if pending.clearsBriefBox { manager.brief = "" }

        // An iterated request's named route stands unless the person changed model or effort on the sheet.
        let changedOnSheet = host.map { Self.differsFromDefaults(choice, $0.settings.dispatchDefaults(for: verb),
                                                                 verb: verb) } ?? false
        if host?.settings.backgroundModelRoutingMode == .automatic
            || (pending.requestedRoute != nil && !changedOnSheet) {
            resolveLookupDispatch(
                session: session, pending: pending, verb: verb, fallback: choice,
                request: pending.requestedRoute ?? .init()
            )
        } else {
            launch(session: session, pending: pending, verb: verb, choice: choice, named: true, source: "manual")
        }
    }

    /// `DispatchOptionsView` seeds the sheet from the saved defaults.
    private static func differsFromDefaults(_ choice: DispatchChoice, _ defaults: DispatchChoice,
                                            verb: LookupVerb) -> Bool {
        let effort = HarnessRegistry.current.adapter(for: verb)?
            .compatibleEffort(defaults.effort, model: defaults.model) ?? .modelDefault
        return choice.model != defaults.model || choice.effort != effort
    }

    /// The operation id keeps the brief pending until routing finishes, so a repeated tool call is harmless.
    package func resolveLookupDispatch(
        session: AgentSession,
        pending: PendingDispatchBrief,
        verb: LookupVerb,
        fallback: DispatchChoice,
        request: BackgroundRouteRequest = .init(),
        pendingOperationID: UUID? = nil,
        moving: Bool = false,
        replacingRun: WorkRun? = nil,
        requestedRoute: BackgroundRouteRequest? = nil,
        stillWanted: (@MainActor () -> Bool)? = nil
    ) {
        Task { [weak self, weak host = self.host] in
            guard let host else { return }
            // The one place the model setting counts: Jev chooses only in automatic mode.
            let resolution = host.settings.backgroundModelRoutingMode == .automatic
                ? await host.resolveBackgroundRoute(
                    brief: pending.brief, verb: verb, fallback: fallback, request: request, cwd: session.cwd)
                : (choice: BackgroundRoutePlan.saved(fallback, keeping: request, verb: verb),
                   source: "saved defaults")
            guard let self else { return }
            // Routing is async: drop a workflow step whose workflow or board ended meanwhile.
            if let stillWanted, !stillWanted() {
                Trace.line("lookup dispatch dropped: no longer wanted task=\(pending.taskID?.uuidString.lowercased() ?? "none")")
                return
            }

            if let pendingOperationID {
                guard self.pendingLookupDispatch?.pending.operationID == pendingOperationID else { return }
                self.pendingLookupDispatch = nil
                if pending.clearsBriefBox { self.manager.brief = "" }
            }

            self.launch(
                session: session, pending: pending, verb: verb, choice: resolution.choice,
                named: request.model != nil || request.resolvedHarness != nil,
                source: resolution.source, moving: moving,
                replacingRun: replacingRun, requestedRoute: requestedRoute
            )
        }
    }

    /// Choice time for a concrete route: `BackgroundRoutePlan.launchable` keeps it, moves a saved or Jev route
    /// to the board's agent out loud, or asks. `named`: the person chose this route, so it is never replaced.
    package func launch(
        session: AgentSession,
        pending: PendingDispatchBrief,
        verb: LookupVerb,
        choice: DispatchChoice,
        named: Bool,
        source: String,
        moving: Bool = false,
        replacingRun: WorkRun? = nil,
        requestedRoute: BackgroundRouteRequest? = nil
    ) {
        guard let host else { return }
        let board = manager.lookupVerb(forSessionID: session.sessionID).map {
            (verb: $0, choice: host.settings.dispatchDefaults(for: $0))
        }
        switch BackgroundRoutePlan.launchable(verb: verb, choice: choice, named: named, board: board,
                                              facts: service.launchFacts) {
        case let .route(verb, choice, line):
            var pending = pending
            if let line {
                host.speakAside(for: session, lane: pending.lane, as: .aside, line)
                pending.replySaidHandOff = true
            }
            startLookupDispatch(session: session, pending: pending, verb: verb, choice: choice,
                                source: line == nil ? source : "board agent", moving: moving,
                                replacingRun: replacingRun, requestedRoute: requestedRoute)
        case let .ask(question):
            if replacingRun == nil {
                service.holdForRouteAnswer(session: session, pending: pending, verb: verb, question: question)
            } else {
                // The run being moved keeps running; the next route the person names moves it.
                host.speakAside(for: session, lane: pending.lane, as: .aside, question)
            }
        }
    }

    /// The only launching path, so the audit row names the choice the CLI actually receives.
    package func startLookupDispatch(
        session: AgentSession,
        pending: PendingDispatchBrief,
        verb: LookupVerb,
        choice: DispatchChoice,
        source: String,
        moving: Bool = false,
        replacingRun: WorkRun? = nil,
        requestedRoute: BackgroundRouteRequest? = nil
    ) {
        guard let host else { return }
        let savedLane = host.lineLane
        host.lineLane = pending.lane
        defer { host.lineLane = savedLane }
        if let replacingRun {
            // The run may have changed while Jev decided; recheck before creating a new one.
            let scoped = manager.lookups.runs(inScopeOf: session.sessionID)
            let selected = BackgroundTaskRerouteCommit.Run(
                id: replacingRun.id, isTerminal: replacingRun.state.isTerminal)
            let current = scoped.first(where: { $0.id == replacingRun.id }).map {
                BackgroundTaskRerouteCommit.Run(id: $0.id, isTerminal: $0.state.isTerminal)
            }
            guard BackgroundTaskRerouteCommit.targetIsCurrent(
                selected: selected, current: current,
                latestRunID: latestBackgroundRun(in: session)?.id)
            else {
                Trace.line("background reroute op=\(pending.operationID) outcome=stale-target"
                           + " old=\(replacingRun.id) new=nil")
                host.speakAside(for: session, lane: nil, as: .aside, "That task changed while I was choosing the route. Tell me which task to move now.")
                return
            }
            guard let model = BackgroundModelCatalog.model(id: choice.model),
                  model.isDispatchSupported, model.harness == verb,
                  ReasoningEffort.available(for: verb, model: choice.model).contains(choice.effort),
                  requestedRoute?.model.map({ $0.id == choice.model }) != false,
                  requestedRoute?.effort.map({ $0 == choice.effort }) != false,
                  requestedRoute?.resolvedHarness.map({ $0 == verb }) != false
            else {
                Trace.line("background reroute op=\(pending.operationID) outcome=invalid-route"
                           + " old=\(replacingRun.id) new=nil"
                           + " harness=\(verb.rawValue) model=\(choice.model) effort=\(choice.effort.rawValue)")
                host.speakAside(for: session, lane: nil, as: .aside, "I couldn't use that model and reasoning combination. Which supported route should I use?")
                return
            }
        }
        // Backstop: the route was chosen upstream; one that cannot launch is refused here, never re-decided.
        if let failed = RouteLaunchCheck.failure(verb: verb, model: choice.model, facts: service.launchFacts) {
            Trace.line("lookup dispatch op=\(pending.operationID) refused verb=\(verb.rawValue) model=\(choice.model)"
                       + " reason=\(RouteLaunchCheck.reason(failed))")
            host.speakAside(for: session, lane: nil, as: .aside,
                            RouteLaunchCheck.problem(failed, verb: verb, account: service.launchFacts(verb).account) + ".")
            return
        }
        // The tour's script job planned all six steps at default effort (186 s to first line); use low.
        var choice = choice
        if replacingRun == nil, choice.effort != .low,
           ChatReplayBoards.shared.isExpectedScriptBrief(pending.brief),
           ReasoningEffort.available(for: verb, model: choice.model).contains(.low) {
            Trace.line("lookup dispatch op=\(pending.operationID) script job effort=low"
                       + " was=\(choice.effort.flagValue ?? "model-default")")
            choice.effort = .low
        }
        // SessionManager deduplicates in-flight requests; the brief is not retained after completion.
        Trace.line("lookup dispatch op=\(pending.operationID) requested source=\(source)"
                   + " verb=\(verb.rawValue) model=\(choice.model)"
                   + " effort=\(choice.effort.flagValue ?? "model-default")"
                   + Self.governanceFields(verb: verb, choice: choice)
                       .map { " \($0.traceName)=\($0.value)" }.joined())
        // Refinements of running work never reach here: `routeToOpenTask` sends them to the task.
        let brief = pending.brief
        guard let boardID = manager.conversationScope(for: session).boardID else {
            Trace.line("lookup dispatch op=\(pending.operationID) refused: the session belongs to no board")
            host.speakAside(for: session, lane: nil, as: .aside, SessionManager.BoardlessSession().errorDescription ?? "")
            return
        }
        var job = pending.job(boardID: boardID, verb: verb, choice: choice)
        // A reroute moves a run that was already told its iteration count.
        let iterates = pending.iterations > 1 && replacingRun == nil
        if iterates {
            let first = IterationLoop.firstIterationBrief(pending.agentBrief, brief: manager.brief(for: job),
                                                          total: pending.iterations)
            job.turn?.brief = first
        }
        guard let started = manager.run(job) else { return }
        Trace.line("lookup dispatch op=\(pending.operationID) result-run=\(started.id) lane=\(pending.lane.rawValue)")
        AgentRunDiagnosticsStore.noteRoute(runID: started.id, brief: brief, source: source)
        if iterates { iterationLoop?.begin(taskID: started.taskID, total: pending.iterations) }
        var partialReceipt: String?
        if let replacingRun {
            // `lookUp` may return an existing run on dedup; a failure leaves the old run alone.
            let scoped = manager.lookups.runs(inScopeOf: session.sessionID)
            let createdID = BackgroundTaskRerouteCommit.createdRunID(
                selectedRunID: replacingRun.id, returnedRunID: started.id,
                scopedRuns: scoped.map { .init(id: $0.id, isTerminal: $0.state.isTerminal) })
            guard let createdID else {
                Trace.line("background reroute op=\(pending.operationID) outcome=launch-refused"
                           + " old=\(replacingRun.id) new=\(started.id)")
                host.speakAside(for: session, lane: nil, as: .aside, replacingRun.state.isTerminal
                                 ? "I couldn't start that task again."
                                 : "I couldn't start the replacement. The original task is still running.")
                return
            }
            ProductRunEvents.rerouted(from: replacingRun.verb, to: verb)
            if !replacingRun.state.isTerminal,
               manager.lookups.runs.first(where: { $0.id == replacingRun.id })?.state.isTerminal == false {
                reroutedRunDestinations[replacingRun.id] = verb.displayName + " " + choice.model
                manager.lookups.cancel(replacingRun.id)
            }
            let oldState = manager.lookups.runs.first(where: { $0.id == replacingRun.id })?.state
            if !replacingRun.state.isTerminal, oldState != .cancelled {
                reroutedRunDestinations[replacingRun.id] = nil
                partialReceipt = oldState?.isTerminal == true
                    ? "The new task started, and the original had already finished."
                    : "The new task started, but the original is still running."
            }
            Trace.line("background reroute op=\(pending.operationID)"
                       + " outcome=\(partialReceipt == nil ? "started" : "partial")"
                       + " old=\(replacingRun.id) new=\(createdID)"
                       + " harness=\(verb.rawValue) model=\(choice.model) effort=\(choice.effort.rawValue)")
        }
        host.recordTransfer(
            lane: .dispatch,
            source: "Dispatch options (\(source))",
            destination: "Background agent",
            fields: lookupFields(
                session: session, pending: pending, verb: verb,
                choice: choice, status: "started run \(started.id.uuidString.lowercased())"
            )
        )
        // One hand-off line per dispatch, and it is the voice's.
        if partialReceipt == nil, !moving, HandOffLine.isVoiceOwned(pending.operationID) {
            Trace.line("lookup dispatch op=\(pending.operationID) route line not said: the voice owns the hand-off")
            return
        }
        if partialReceipt == nil, !moving, HandOffLine.saysOnStart(pending.operationID) {
            Trace.line("lookup dispatch op=\(pending.operationID) hand-off said by the voice: lookup started")
            host.speakVoiceHandOff(for: session, lane: pending.lane, op: pending.operationID, runID: started.id,
                                   brief: pending.brief)
            return
        }
        if partialReceipt == nil, !moving, pending.replySaidHandOff {
            Trace.line("lookup dispatch op=\(pending.operationID) route line not said: Canvas's notice said the hand-off")
            return
        }
        host.speakAside(for: session, lane: nil, as: .aside, partialReceipt
                         ?? Self.dispatchAnnouncement(verb: verb, choice: choice, moving: moving))
    }

    /// `moving` changes only the verb; the route is named identically. `nonisolated` so `SimCheck` records the app's sentence.
    package nonisolated static func dispatchAnnouncement(verb: LookupVerb, choice: DispatchChoice,
                                                         moving: Bool = false) -> String {
        let harness = verb.displayName
        let effort = choice.effort == .modelDefault
            ? "the model's default reasoning"
            : "\(choice.effort.displayName.lowercased()) reasoning"
        let opening = moving ? "Moving that to" : "Sending this to"
        return "\(opening) \(harness) using \(choice.model) with \(effort)."
    }

    package func cancelLookupDispatch() {
        if let (session, pending, verb) = pendingLookupDispatch {
            host?.recordTransfer(
                lane: .cancelled,
                source: "Dispatch options",
                destination: "Background agent",
                fields: lookupFields(session: session, pending: pending, verb: verb,
                                     choice: nil, status: "cancelled by user")
            )
        }
        pendingLookupDispatch = nil
        isShowingDispatchOptions = false
        Trace.line("lookup dispatch cancelled by user")
    }

    package func cancelLookupDispatch(onSessionID sessionID: String) {
        if let pending = pendingLookupDispatch, pending.session.sessionID == sessionID {
            cancelLookupDispatch()
        }
    }

    package func completeHeldDispatch(session: AgentSession,
                                      pending: PendingDispatchBrief,
                                      route: BackgroundRoutePreference) {
        guard let host else { return }
        let savedLane = host.lineLane
        host.lineLane = pending.lane
        defer { host.lineLane = savedLane }
        let verb = BackgroundRoutePlan.verb(
            preference: route,
            board: manager.lookupVerb(forSessionID: session.sessionID),
            tool: pendingLookupDispatch?.verb ?? HarnessRegistry.current.defaultID)
        switch BackgroundRoutePlan.plan(preference: route, verb: verb, facts: service.launchFacts) {
        case let .clarify(question):
            // Still held: a bad answer does not discard the request.
            host.speakAside(for: session, lane: nil, as: .aside, question)
        case let .send(request):
            heldRouteQuestion = nil
            pendingLookupDispatch = (session, pending, verb)
            Trace.line("held brief completed by a spoken route: verb=\(verb.rawValue)"
                       + " brief=\(pending.brief.prefix(60))")
            if pending.iterations > 1 {
                var pending = pending
                pending.requestedRoute = request
                pendingLookupDispatch = (session, pending, verb)
                isShowingDispatchOptions = true
                Trace.line("lookup dispatch sheet forced: iterations=\(pending.iterations)")
                return
            }
            resolveLookupDispatch(
                session: session, pending: pending, verb: verb,
                fallback: host.settings.dispatchDefaults(for: verb),
                request: request,
                pendingOperationID: pending.operationID
            )
        }
    }

    /// Used by a reroute when nothing is running.
    package func latestBackgroundRun(in session: AgentSession) -> WorkRun? {
        manager.lookups.runs(inScopeOf: session.sessionID).max {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.id.uuidString > $1.id.uuidString
        }
    }

    private func lookupFields(
        session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb,
        choice: DispatchChoice?, status: String
    ) -> [(String, String)] {
        var fields: [(String, String)] = [
            ("status", status),
            ("session.id", session.sessionID),
            ("session.cwd", session.cwd),
            ("verb", verb.rawValue),
            ("brief", pending.brief),
            ("originIslandID", pending.originIslandID ?? "—"),
            ("subjectIslandID", pending.subjectIslandID ?? "—"),
            ("subjectBlockID", pending.subjectBlockID ?? "—"),
            ("reader", pending.reader ?? "—"),
            ("form", pending.form.map(String.init(describing:)) ?? "—"),
            ("said", pending.said ?? "—")
        ]
        if let choice {
            fields += [
                ("model", choice.model),
                ("effort", choice.effort.flagValue ?? "model-default")
            ]
            fields += Self.governanceFields(verb: verb, choice: choice).map { ($0.field, $0.value) }
        }
        return fields
    }

    /// Only the governance field this harness actually reads: permission mode or sandbox.
    package nonisolated static func governanceFields(verb: LookupVerb, choice: DispatchChoice)
        -> [(field: String, traceName: String, value: String)] {
        switch HarnessRegistry.current.adapter(for: verb)?.capabilities.governance {
        case .permissionMode?:
            return [("permissionMode", "permission", choice.permissionMode.flagValue ?? "inherit")]
        case .sandbox?:
            return [("codexSandbox", "sandbox", choice.codexSandbox.flagValue ?? "inherit")]
        case .none?, nil:
            return []
        }
    }
}
