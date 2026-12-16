import Base
import Foundation

// Routes both consent sources (agent reports, asked tool calls) into `ConsentCoordinator`, which takes the first answer from any surface.

@MainActor
package protocol ConsentVoice: AnyObject {
    var permissions: PermissionBroker? { get set }
    var consents: ConsentCoordinator? { get set }
    var runForPermissionToken: ((String) -> WorkRun?)? { get set }
    func silencePermissionQuestion(_ requestID: String)
    func speakPermissionQuestion(_ text: String, owner: String?) async
    func speakNotice(_ text: String, urgency: Urgency, lane: TurnLane,
                     scope: ConversationScope?, owner: String?) async
    func armConsentQuestion(_ consent: ConsentCoordinator.Consent, typedScope: ConversationScope?) async -> Bool
    func withdrawConsentQuestion(_ id: String)
    /// Said on the board in a call, else a notification, as the notification settings decide.
    func announceAgentQuestion(_ question: AgentQuestion, boardID: UUID)
}

package enum ConsentIslandMessage: Sendable, Equatable {
    case decision(id: String, question: String, options: [String], typed: Bool = false, multiSelect: Bool = false)
    case closeDecision(id: String)
}

@MainActor
package protocol ConsentHost: AnyObject {
    var eventSink: any EventSink { get }
    func reportUrgency(for kind: Decide.NoticeKind) -> Urgency
    func postSystemNotification(_ plan: SystemNotification.Plan)
    func withdrawSystemNotification(identifier: String)
    func withdrawBanner(id: SessionNotification.ID)
    /// Nothing when the board's canvas is not open.
    func sendConsentToIsland(_ message: ConsentIslandMessage, boardID: UUID, islandID: String)
}

@MainActor
package final class ConsentWiring {
    private let manager: SessionManager
    private let consents: ConsentCoordinator
    private weak var voice: (any ConsentVoice)?
    package weak var host: (any ConsentHost)?

    package init(manager: SessionManager, consents: ConsentCoordinator,
                 voice: any ConsentVoice, host: (any ConsentHost)? = nil) {
        self.manager = manager
        self.consents = consents
        self.voice = voice
        self.host = host
    }

    package func install() {
        let broker = manager.permissions
        voice?.permissions = broker
        voice?.consents = consents
        // Routed by the asking run's lane; the token is the run's id.
        voice?.runForPermissionToken = { [weak self] token in
            self?.manager.lookups.runs.first { $0.id.uuidString.lowercased() == token }
        }
        broker.onSilence = { [weak self] requestID in
            self?.voice?.silencePermissionQuestion(requestID)
        }
        // Not used while `consent` is set; kept for a broker without one.
        broker.speak = { [weak self] text, requestID in
            await self?.voice?.speakPermissionQuestion(text, owner: requestID)
        }
        broker.listenForReply = nil
        broker.consent = { [weak self] pending in self?.openPermissionConsent(pending) }
        broker.routeAnswer = { [weak self] requestID, decision, via in
            guard let self, let consent = self.consents.consent(forRequest: requestID) else { return false }
            let route: ConsentRoute = via == "os notification" ? .osNotification : .board
            switch decision {
            case .allow, .answered:
                return self.consents.answer(consent.id, granted: true, via: route)
            case .allowWithSuggestion:
                return self.consents.answer(consent.id, granted: true, allowAll: true, via: route)
            case .deny:
                return self.consents.answer(consent.id, granted: false, via: route)
            }
        }
        // The bell row is the coordinator's (`onOpened`).
        broker.onAsked = { [weak self] pending in
            Trace.line("permission surface OS-NOTIFICATION posting request=\(pending.id) "
                       + "board=\(pending.source.boardName)")
            self?.host?.postSystemNotification(SystemNotification.plan(for: pending))
        }
        broker.onClosed = { [weak self] requestID in
            guard let self else { return }
            self.host?.withdrawSystemNotification(identifier: SystemNotification.identifier(forRequestID: requestID))
            self.consents.requestClosed(requestID)
        }
        installQuestions()
        manager.notifications.onAction = { [weak self] id, action in
            self?.consents.answer(id, granted: action == .allow, via: .bell)
        }

        consents.urgency = { [weak self] in self?.host?.reportUrgency(for: .consent) ?? .waitForPause }
        consents.trace = { Trace.line($0) }
        consents.sendEvent = { [weak self] event in self?.host?.eventSink.receive(event) }
        consents.sendToTask = { [weak self] event, task in
            guard let lookups = self?.manager.lookups else { return }
            // The agent's task is usually done, so the answer resumes it as a follow-up.
            if lookups.send(event, to: task) == .noOpenTask {
                _ = lookups.followUp(event, to: task)
            }
        }
        consents.answerPermission = { [weak self] requestID, verdict in
            guard let broker = self?.manager.permissions,
                  let pending = broker.pending.first(where: { $0.id == requestID }) else { return false }
            let decision: PermissionDecision
            switch verdict {
            case .allow: decision = .allow
            case .allowAll: decision = pending.suggestion.map { .allowWithSuggestion($0) } ?? .allow
            case .deny: decision = .deny(reason: PermissionBroker.deniedReason)
            case .timedOut: decision = .deny(reason: "nobody answered within a minute")
            case .conditionUnconfirmed:
                decision = .deny(reason: "the person said yes only on a condition that cannot be checked yet")
            }
            return broker.decide(requestID: requestID, decision: decision, via: "consent")
        }
        consents.speak = { [weak self] line, consent in
            guard let self else { return }
            let scope = self.run(forConsent: consent)?.scope
            let voice = self.voice
            // A typed run's lines go to its transcript, as its question did.
            Task { await voice?.speakNotice(line, urgency: .waitForPause, lane: consent.lane, scope: scope, owner: nil) }
        }
        // Through the text-only gate when one is up, so a typed yes answers it.
        consents.writeQuestion = { [weak self] consent in
            guard let self, let scope = self.run(forConsent: consent)?.scope else { return }
            let voice = self.voice
            Task { _ = await voice?.armConsentQuestion(consent, typedScope: scope) }
        }
        consents.showDecision = { [weak self] consent, options in
            self?.sendConsentToIsland(.decision(id: consent.id, question: consent.question, options: options),
                                      consent: consent)
        }
        consents.onOpened = { [weak self] consent in
            guard let self else { return }
            self.manager.notifications.post(
                sessionLabel: consent.asker, kind: .permission, detail: consent.question,
                permissionRequestID: consent.id, actions: [.allow, .deny],
                boardID: self.boardID(forConsent: consent))
            if consent.source == .agent {
                self.host?.postSystemNotification(SystemNotification.plan(
                    consentID: consent.id, asker: consent.asker, question: consent.question,
                    sessionID: self.run(forConsent: consent)?.scope.sessionID ?? ""))
            }
        }
        consents.onSettled = { [weak self] consent in
            guard let self else { return }
            self.voice?.withdrawConsentQuestion(consent.id)
            self.sendConsentToIsland(.closeDecision(id: consent.id), consent: consent)
            self.host?.withdrawSystemNotification(identifier: SystemNotification.identifier(forRequestID: consent.id))
            // A question that takes a late answer keeps its sidebar row, except a timed-out one: the island closes it.
            // A conditional yes keeps its row: the spoken line points the person there.
            guard consent.state == .timedOut || !consent.state.takesLateAnswer else { return }
            for id in self.manager.notifications.dismiss(matching: consent.id) {
                self.host?.withdrawBanner(id: id)
            }
        }
    }

    // MARK: - The macOS notification's buttons

    /// The consent id travels as the request id, for both sources.
    package func permissionNotificationAction(id: String, action: SystemNotification.Action) {
        guard self.consents.consent(id) != nil else { return }
        switch action {
        case .allow: self.consents.answer(id, granted: true, via: .osNotification)
        case .allowEdits: self.consents.answer(id, granted: true, allowAll: true, via: .osNotification)
        case .deny: self.consents.answer(id, granted: false, via: .osNotification)
        }
    }

    // MARK: - Opening

    package func openAgentConsent(_ request: Decide.ConsentRequest, task: UUID?) {
        let run = task.flatMap { id in manager.lookups.runs.last { $0.taskID == id } }
        consents.open(.agent, task: task, effect: request.effect, question: request.question,
                      asker: run.flatMap(boardName(of:)) ?? "", lane: run?.lane == .typed ? .typed : .spoken)
    }

    private func openPermissionConsent(_ pending: PermissionBroker.Pending) {
        let run = manager.lookups.runs.first { $0.id.uuidString.lowercased() == pending.source.token }
        consents.open(
            .permission(requestID: pending.id), task: run?.taskID,
            effect: .other(PermissionBroker.actionPhrase(for: pending.request)),
            question: pending.writtenQuestion, asker: pending.source.boardName,
            offersAllowAll: pending.suggestion != nil, lane: run?.lane == .typed ? .typed : .spoken)
    }

    // MARK: - The island's decision piece

    /// The gate starts listening, and the asking run's island shows the buttons.
    package func showConsentDecision(question: String, options: [String], task: UUID?) async {
        guard let consent = consents.openConsent(question: question, task: task) else {
            Trace.line("consent decision with no open consent — \(question.prefix(60))")
            return
        }
        _ = await voice?.armConsentQuestion(consent, typedScope: nil)
        sendConsentToIsland(.decision(id: consent.id, question: question, options: options), consent: consent)
    }

    package static let consentDecisionActionType = "decision"

    /// Goes straight to the coordinator, not the voice model: the press is the answer.
    package func answerConsentDecision(actionType: String, paramsJSON: String) -> Bool {
        guard actionType == Self.consentDecisionActionType else { return false }
        guard let data = paramsJSON.data(using: .utf8),
              let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = params["id"] as? String, let choice = params["choice"] as? String else {
            Trace.line("consent decision press unreadable: \(paramsJSON.prefix(120))")
            return true
        }
        if let question = manager.lookups.questions.first(where: { $0.item(forPiece: id) != nil }) {
            manager.lookups.answerQuestion(question.id, item: question.item(forPiece: id)?.question,
                                           with: choice, via: "island")
            return true
        }
        let granted = ["yes", "allow"].contains(choice.lowercased())
        consents.answer(id, granted: granted, via: .island)
        return true
    }

    private func sendConsentToIsland(_ message: ConsentIslandMessage, consent: ConsentCoordinator.Consent) {
        guard let run = run(forConsent: consent), let boardID = run.scope.boardID else { return }
        guard let islandID = run.workIslandID else { return }
        host?.sendConsentToIsland(message, boardID: boardID, islandID: islandID)
    }

    // MARK: - An agent's question to the person

    /// The question shows on the island its run works on; the voice says it only in a call on that board;
    /// anywhere else it is a notification whose Show opens the island.
    private func installQuestions() {
        let lookups = manager.lookups
        lookups.onQuestionAsked = { [weak self] question, run, restored in
            guard let self, let boardID = run.scope.boardID else { return }
            if let island = question.islandID {
                for item in question.items where question.answers[item.question] == nil {
                    self.host?.sendConsentToIsland(
                        .decision(id: question.pieceID(item),
                                  question: item.header.isEmpty ? item.question : "\(item.header): \(item.question)",
                                  options: item.options.map(\.label), typed: true, multiSelect: item.multiSelect),
                        boardID: boardID, islandID: island)
                }
            }
            if !restored { self.voice?.announceAgentQuestion(question, boardID: boardID) }
        }
        lookups.onQuestionChanged = { [weak self] question, open in
            guard let self, let island = question.islandID,
                  let boardID = lookups.runs.first(where: { $0.id == question.runID })?.scope.boardID else { return }
            for item in question.items where !open || question.answers[item.question] != nil {
                self.host?.sendConsentToIsland(.closeDecision(id: question.pieceID(item)),
                                               boardID: boardID, islandID: island)
            }
        }
    }

    // MARK: - Reports

    /// The coordinator says the outcome; the report's own notice is not said too.
    package func consentConditionChecked(_ report: Decide.Report) -> Bool {
        guard let task = report.task else { return false }
        return consents.conditionChecked(task: task, result: report.consentCondition)
    }

    // MARK: - Helpers

    private func run(forConsent consent: ConsentCoordinator.Consent) -> WorkRun? {
        if case let .permission(requestID) = consent.source,
           let token = manager.permissions.pending.first(where: { $0.id == requestID })?.source.token,
           let run = manager.lookups.runs.first(where: { $0.id.uuidString.lowercased() == token }) {
            return run
        }
        guard let task = consent.task else { return nil }
        return manager.lookups.runs.last { $0.taskID == task }
    }

    /// `nil` when neither is known ("Unassigned").
    private func boardID(forConsent consent: ConsentCoordinator.Consent) -> UUID? {
        if let id = run(forConsent: consent)?.scope.boardID { return id }
        guard case let .permission(requestID) = consent.source,
              let sessionID = manager.permissions.pending.first(where: { $0.id == requestID })?.source.sessionID
        else { return nil }
        return SessionManager.boardID(forSessionID: sessionID, in: manager.boards)
    }

    private func boardName(of run: WorkRun) -> String? {
        run.scope.boardID.flatMap { id in manager.boards.first { $0.id == id }?.name }
    }
}
