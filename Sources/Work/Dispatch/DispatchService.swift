import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

@MainActor
package protocol DispatchHost: DispatchLaunchHost {
    func confirmLookupDispatch(choice: DispatchChoice, operationID: UUID?)
    func resolveDispatch(session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb,
                                  fallback: DispatchChoice, request: BackgroundRouteRequest,
                                  pendingOperationID: UUID?)
    func completeHeldDispatch(session: AgentSession, pending: PendingDispatchBrief,
                              route: BackgroundRoutePreference)
    func dispatchSheetChanged()
    func routeQuestionHeldChanged(_ held: Bool)
}

/// Words the dispatch decision takes from Compose and Decide; Work imports neither, so `CanvasAssembly` implements it.
@MainActor
package protocol DispatchWording {
    func taskEventLine(for outcome: TaskEventOutcome, proposal: TaskProposal?, words: String) -> String?
    var backgroundWorkNotice: String { get }
    func heldRouteAnswer(brief: String, spokenRoute: BackgroundRoutePreference?) -> BackgroundRoutePreference?
}

/// The dispatch decision for a confirmed brief, and the state the dispatch sheet reads.
@MainActor
@Observable
package final class DispatchService {
    @ObservationIgnored package var presentBrief: ((AgentSession, ConfirmedBrief, LookupVerb) -> Bool)?
    @ObservationIgnored package var approveFocusedBrief: ((AgentSession) -> Bool)?
    @ObservationIgnored package var briefReviewPolicy: () -> BriefReviewPolicy = { .shipped }
    @ObservationIgnored package weak var host: (any DispatchHost)?
    /// What `RouteLaunchCheck` reads about a harness; tests replace it.
    @ObservationIgnored package var launchFacts: (LookupVerb) -> RouteLaunchCheck.Facts = RouteLaunchCheck.liveFacts
    @ObservationIgnored private let manager: SessionManager
    @ObservationIgnored private let wording: any DispatchWording

    package init(manager: SessionManager, wording: any DispatchWording) {
        self.manager = manager
        self.wording = wording
    }

    package var isShowingOptions: Bool {
        get { showingOptions }
        // With a sheet waiting, a bare yes is its answer, not a new request.
        set { showingOptions = newValue; host?.dispatchSheetChanged() }
    }
    private var showingOptions = false

    /// Held here because the sheet can stay open across turns and its anchors cannot be re-derived.
    package var pending: (
        session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb
    )? {
        get { pendingBrief }
        set { pendingBrief = newValue; host?.dispatchSheetChanged() }
    }
    private var pendingBrief: (session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb)?

    /// Nil when no sheet is up.
    package var selection: DispatchChoice? {
        get { sheetSelection }
        set { sheetSelection = newValue }
    }
    private var sheetSelection: DispatchChoice?

    /// Set while `pending` is held over a route question; the next utterance naming a route completes it.
    /// Dropped aloud when different work is asked for; ordinary conversation keeps it.
    package var heldRouteQuestion: (sessionID: String, operationID: UUID)? {
        get { heldQuestion }
        set { heldQuestion = newValue; host?.routeQuestionHeldChanged(newValue != nil) }
    }
    private var heldQuestion: (sessionID: String, operationID: UUID)?

    /// Nil when no sheet is up; with a sheet waiting, a bare yes is its answer.
    package var sheetScope: ConversationScope? {
        isShowingOptions ? pending.map { manager.conversationScope(for: $0.session) } : nil
    }

    package var pendingVerb: LookupVerb { pending?.verb ?? HarnessRegistry.current.defaultID }

    /// A spoken yes presses Send on the sheet waiting on this board.
    package func sheetWaits(on session: AgentSession) -> Bool {
        guard isShowingOptions, let held = pending else { return false }
        return manager.conversationScope(for: held.session) == manager.conversationScope(for: session)
    }

    private func voiceYesSendsPendingSheet(for session: AgentSession, host: any DispatchHost) -> Bool {
        guard sheetWaits(on: session), let held = pending else { return false }
        let choice = selection ?? host.settings.dispatchDefaults(for: pendingVerb)
        Trace.line("lookup dispatch sheet sent by a spoken yes model=\(choice.model)"
                   + " effort=\(choice.effort.flagValue ?? "model-default")")
        host.speakAside(for: session, lane: nil, as: .aside, "Starting the agent.")
        host.confirmLookupDispatch(choice: choice, operationID: held.pending.operationID)
        return true
    }

    /// Throws `CancellationError` when the app is gone.
    /// `verbIsChosen`: the board's harness does not replace it. `handOffSaid`: skip the route line.
    package func dispatch(session: AgentSession, confirmed: ConfirmedBrief,
                          verb: LookupVerb, verbIsChosen: Bool = false,
                          handOffSaid: Bool = false) throws -> VoiceDispatchDisposition {
        let op = confirmed.operationID?.uuidString ?? "none"
        guard let host else {
            Trace.line("dispatch service no host op=\(op)")
            throw CancellationError()
        }
        Trace.line("dispatch service start op=\(op) verb=\(verb.rawValue) proposal=\(confirmed.taskProposal.map { "\($0)" } ?? "none") "
                   + "reviewedDocument=\(confirmed.reviewedDocument) review=\(confirmed.review != nil) "
                   + "presentBrief=\(presentBrief != nil)")
        // The voice owns the hand-off only when the dispatch goes out on its own; every other exit releases it.
        var goesOut = false
        defer {
            if !goesOut, let op = confirmed.operationID, HandOffLine.release(op) {
                if let (heldSession, held, heldVerb) = self.pending, held.operationID == op {
                    var released = held
                    released.replySaidHandOff = false
                    self.pending = (heldSession, released, heldVerb)
                }
                Trace.line("lookup dispatch op=\(op) hand-off released: the dispatch did not go out on its own")
            }
        }
        // A yes presses Send on a waiting sheet, checked before task routing.
        if TaskEvent.answersPendingSheet(utterance: confirmed.utterance, brief: confirmed.brief,
                                         proposal: confirmed.taskProposal,
                                         sheetWaiting: self.sheetWaits(on: session)),
           self.voiceYesSendsPendingSheet(for: session, host: host) {
            Trace.line("dispatch service sent op=\(op) by=pending_sheet_yes")
            return .sent
        }
        if !confirmed.reviewedDocument, confirmed.taskProposal == .confirm,
           approveFocusedBrief?(session) == true {
            Trace.line("dispatch service sent op=\(op) by=approve_focused_brief")
            return .sent
        }
        if !confirmed.reviewedDocument, confirmed.taskProposal != .confirm,
           confirmed.taskProposal != .refine, let presentBrief,
           opensBrief(confirmed.review, words: confirmed.utterance ?? confirmed.brief, op: op) {
            Trace.line("dispatch service presenting brief op=\(op)")
            guard presentBrief(session, confirmed, verb) else {
                Trace.line("dispatch service present brief refused op=\(op)")
                throw NSError(domain: "CanvasBrief", code: 1, userInfo: [NSLocalizedDescriptionKey: "Open this request’s board to review its brief before sending."])
            }
            Trace.line("dispatch service awaiting brief review op=\(op)")
            return .awaitingBriefReview
        }
        Trace.line("dispatch service routing op=\(op)")
        var asksBeforeSending = false
        switch confirmed.reviewedDocument ? TaskDispatchRoute.openTask : self.manager.routeDispatch(
            brief: confirmed.brief, utterance: confirmed.utterance,
            proposal: confirmed.taskProposal, from: session,
            confirmsNewWork: host.settings.dispatchPolicy == .confirmEverything,
            namesRoute: confirmed.backgroundRoute.map { !$0.isEmpty } ?? false,
            targetTask: confirmed.operationID.flatMap(TurnRecords.record(for:))?.run.taskID,
            changesProject: confirmed.presentation?.changesProject, op: confirmed.operationID) {
        case let .event(outcome):
            Trace.line("lookup dispatch sent to the open task: \(confirmed.brief.prefix(60))")
            switch outcome {
            case let .resumed(runID), let .queued(runID), let .delivered(runID):
                self.manager.linkResumedRun(runID, boardTaskID: confirmed.boardTaskID,
                                            instruction: confirmed.utterance ?? confirmed.brief)
            default:
                break
            }
            // Said here because only the app knows whether it reached an agent; skipped when the reply already said it.
            let reachedTask: Bool
            switch outcome {
            case .delivered, .queued, .resumed: reachedTask = true
            default: reachedTask = false
            }
            if reachedTask, HandOffLine.receiptSaidByVoice(confirmed.operationID) {
                Trace.line("task event line not said: the reply said the receipt op=\(confirmed.operationID?.uuidString ?? "none")")
            } else if let line = self.wording.taskEventLine(for: outcome, proposal: confirmed.taskProposal,
                                                            words: confirmed.utterance ?? confirmed.brief) {
                host.speakAside(for: session, lane: nil, as: .taskEvent(.waitForPause), line)
            }
            return .sentToOpenTask
        case .dropConfirmation:
            // A yes with no open task and no sheet starts nothing, silently.
            Trace.line("lookup dispatch confirmation dropped: no open task — \(confirmed.brief.prefix(60))")
            return .alreadyInFlight
        case .needsConfirmation:
            // Released as a refinement, but its task closed: ask like new work.
            asksBeforeSending = true
        case .openTask:
            break
        }
        // A refinement's turn said nothing; its task closed, so say the new-work line.
        if confirmed.taskProposal == .refine {
            host.speakAside(for: session, lane: nil, as: .aside, self.wording.backgroundWorkNotice)
        }
        // A spoken route preference wins for this request but is never written back to the board.
        let routePreference = confirmed.backgroundRoute
        let routedVerb = BackgroundRoutePlan.verb(
            preference: routePreference,
            board: verbIsChosen ? nil : self.manager.lookupVerb(forSessionID: session.sessionID),
            tool: verb)
        if routedVerb != verb {
            Trace.line("lookup agent corrected by board: tool=\(verb.rawValue) board=\(routedVerb.rawValue)")
        }
        // A repeated tool call must not open another sheet.
        let hasEquivalentPendingRequest = self.pending.map {
            $0.session.sessionID == session.sessionID
                && PendingDispatchBrief.sameRequest($0.pending.brief, confirmed.brief)
        } ?? false
        if hasEquivalentPendingRequest
            || self.manager.hasEquivalentLookupInFlight(confirmed.brief, for: session.sessionID) {
            Trace.line("lookup dispatch retained duplicate request: \(confirmed.brief.prefix(60))")
            return .alreadyInFlight
        }
        // A held brief is dropped aloud when a different request arrives.
        if self.completeHeldRouteQuestion(answeredBy: confirmed) {
            Trace.line("dispatch service sent op=\(op) by=held_route_answer")
            return .sent
        }
        self.dropHeldRouteQuestion(unless: confirmed.brief)
        var pending = PendingDispatchBrief(confirmed)
        pending.lane = host.lineLane ?? .spoken
        if handOffSaid { pending.replySaidHandOff = true }
        self.pending = (session, pending, routedVerb)
        switch BackgroundRoutePlan.plan(preference: routePreference, verb: routedVerb, facts: launchFacts) {
        case let .clarify(question):
            holdForRouteAnswer(session: session, pending: pending, verb: routedVerb, question: question)
            Trace.line("dispatch service held for route op=\(op)")
            return .sent
        // An iterated request always stops at the sheet, which shows the count.
        case let .send(request) where asksBeforeSending || pending.iterations > 1:
            if routePreference?.isEmpty == false {
                pending.requestedRoute = request
                self.pending = (session, pending, routedVerb)
            }
            Trace.line("dispatch service sheet op=\(op) asks=\(asksBeforeSending) iterations=\(pending.iterations) "
                       + "namedRoute=\(routePreference?.isEmpty == false)")
        case let .send(request):
            goesOut = true
            // The row says Canvas chose the route only when nobody named one.
            if routePreference?.isEmpty != false {
                host.recordTransfer(
                    lane: .dispatch,
                    source: "Voice agent",
                    destination: "Background agent (automatic selection)",
                    fields: Self.voiceDispatchFields(session: session, confirmed: confirmed, verb: routedVerb)
                        + [("presentation", "sent after voice confirmation")]
                )
                Trace.line("lookup dispatch automatic after voice confirmation: \(pending.brief.prefix(60))")
            } else {
                Trace.line("dispatch service sending named route op=\(op)")
            }
            host.resolveDispatch(
                session: session, pending: pending, verb: routedVerb,
                fallback: host.settings.dispatchDefaults(for: routedVerb),
                request: request,
                pendingOperationID: pending.operationID
            )
            return .sent
        }
        self.isShowingOptions = true
        host.recordTransfer(
            lane: .dispatch,
            source: "Voice agent",
            destination: "Background agent (pending confirmation)",
            fields: Self.voiceDispatchFields(session: session, confirmed: confirmed, verb: routedVerb)
                + [("presentation", "shown at tool call")]
        )
        Trace.line("lookup dispatch sheet shown at tool call: \(confirmed.brief.prefix(60))")
        return .sent
    }

    /// A brief typed on a headless board takes the same lane as a spoken one.
    package func typedBrief(_ brief: String, verb: LookupVerb, session: AgentSession) {
        guard let host else { return }
        if let presentBrief, opensBrief(nil, words: brief),
           let boardID = manager.conversationScope(for: session).boardID,
           let confirmed = ConfirmedBrief.reviewed(markdown: manager.brief(for: BoardJob(boardID: boardID,
                                                                                          words: [brief]))) {
            if !presentBrief(session, confirmed, verb) {
                host.speakAside(for: session, lane: nil, as: .aside, "Open the board to review this brief before sending.")
            }
            return
        }
        let pending = PendingDispatchBrief(typed: brief)
        self.pending = (session, pending, verb)
        if host.settings.dispatchPolicy != .confirmEverything {
            host.resolveDispatch(
                session: session, pending: pending, verb: verb,
                fallback: host.settings.dispatchDefaults(for: verb),
                request: .init(),
                pendingOperationID: pending.operationID
            )
            Trace.line("typed brief sent: verb=\(verb.rawValue) \(brief.prefix(60))")
            return
        }
        self.isShowingOptions = true
        Trace.line("typed brief intercepted for options: verb=\(verb.rawValue) \(brief.prefix(60))")
    }

    /// `BriefReviewPolicy` decides whether a new request opens its brief for review.
    private func opensBrief(_ carried: BriefReviewSignals?, words: String, op: String = "none") -> Bool {
        let policy = briefReviewPolicy()
        let tail = " op=\(op) detailedCut=\(policy.detailedCut)"
        guard let carried else {
            let signals = BriefReviewSignals(request: words)
            let decision = policy.decide(signals)
            Trace.line(BriefReviewPolicy.traceLine(outcome: decision.outcome, signals) + " by=dispatch_words" + tail)
            return decision.opens
        }
        // A ranked turn's own call carries its `show_brief` ask.
        let decision = policy.decide(carried)
        Trace.line(BriefReviewPolicy.traceLine(outcome: decision.outcome, carried)
                   + (carried.fromRankedTurn ? " by=which_action" : " by=dispatch_service") + tail)
        return decision.opens
    }

    /// Held, not dropped: "use Sonnet" next turn completes this brief. The one place a brief is held over a route question.
    package func holdForRouteAnswer(session: AgentSession, pending: PendingDispatchBrief, verb: LookupVerb,
                                    question: String) {
        self.pending = (session, pending, verb)
        heldRouteQuestion = (session.sessionID, pending.operationID)
        Trace.line("lookup dispatch held for a route answer: \(pending.brief.prefix(60))")
        host?.speakAside(for: session, lane: nil, as: .aside, question)
    }

    /// A route-only request answers the held route question; the held brief goes out unchanged.
    private func completeHeldRouteQuestion(answeredBy confirmed: ConfirmedBrief) -> Bool {
        guard let host,
              let held = heldRouteQuestion,
              let (heldSession, pending, _) = self.pending,
              pending.operationID == held.operationID,
              let route = wording.heldRouteAnswer(
                  brief: confirmed.brief, spokenRoute: confirmed.backgroundRoute)
        else { return false }
        Trace.line("held brief answered by a route-only request: \(confirmed.brief.prefix(60))")
        host.completeHeldDispatch(session: heldSession, pending: pending, route: BackgroundRoutePreference(
            harness: route.harness, model: route.model.map(host.preferredBackgroundModel(for:)),
            effort: route.effort))
        return true
    }

    /// Said aloud so the person never believes a dropped request is queued.
    private func dropHeldRouteQuestion(unless brief: String) {
        guard let held = heldRouteQuestion,
              let (heldSession, pending, _) = self.pending,
              pending.operationID == held.operationID
        else { return }
        guard !PendingDispatchBrief.sameRequest(pending.brief, brief) else { return }
        heldRouteQuestion = nil
        self.pending = nil
        Trace.line("held brief dropped for a new request: \(pending.brief.prefix(60))")
        host?.speakAside(for: heldSession, lane: pending.lane, as: .aside,
                         "I've dropped the earlier request I was holding: \(pending.brief.prefix(60)).")
    }

    /// The block the voice model answers "what's still running?" from.
    package func inFlightSummary(for session: AgentSession) -> String? {
        var lines = [self.manager.inFlightSummary(for: session.sessionID)]
        if let (pendingSession, pending, _) = self.pending,
           pendingSession.sessionID == session.sessionID {
            lines.append("""
                A research request is awaiting the person's choice, not running yet:
                \(pending.brief)
                Do not create, rediscover, or narrate a second request. Answer from the current conversation unless they change this request.
                """)
        }
        let summary = lines.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return summary.isEmpty ? nil : summary
    }

    package static func voiceDispatchFields(
        session: AgentSession, confirmed: ConfirmedBrief, verb: LookupVerb
    ) -> [(String, String)] {
        [
            ("session.id", session.sessionID),
            ("session.cwd", session.cwd),
            ("verb", verb.rawValue),
            ("brief", confirmed.brief),
            ("kind", String(describing: confirmed.kind)),
            ("originIslandID", confirmed.originIslandID ?? "—"),
            ("subjectIslandID", confirmed.subjectIslandID ?? "—"),
            ("subjectBlockID", confirmed.subjectBlockID ?? "—"),
            ("reader", confirmed.reader ?? "—"),
            ("form", confirmed.form.map(String.init(describing:)) ?? "—"),
            ("said", confirmed.said ?? "—")
        ]
    }
}
