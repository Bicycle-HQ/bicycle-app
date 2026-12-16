import Base
import Runtime
import Stage
import CanvasAssembly
import Work
import Foundation

extension AppModel {

    /// Called once, from `init()`, after `wireEvents()`.
    func wireConsent() {
        consentWiring.host = self
        consentWiring.install()
        systemNotifier.onPermissionAction = { [weak self] id, action in
            self?.consentWiring.permissionNotificationAction(id: id, action: action)
        }
        TurnRecords.onWaitClosed { [weak self] op in
            Task { @MainActor in self?.systemNotifier.withdraw(identifier: SystemNotification.waitingIdentifier(op: op)) }
        }
        appEventSink?.onDecision = { [weak self] question, options, task in
            await self?.consentWiring.showConsentDecision(question: question, options: options, task: task)
        }
    }

    func reportUrgency(for kind: Decide.NoticeKind) -> Urgency {
        ReportUrgency.of(kind)
    }
}

extension AppModel {
    /// A banner's Show: what waits on the person, then the newest unread result, then the board's card.
    func showWhatNeedsThePerson(boardID: UUID) {
        if let island = manager.lookups.openQuestions(boardID: boardID).first?.islandID {
            // A background agent's question waits on its run's island.
            return show(boardID: boardID, reason: "notification show") { _ in Address(surface: island) }
        }
        if let wait = TurnRecords.waiting(boardID: boardID)?.waitAddress {
            // A spoken question still waiting, at the place it is about.
            return show(boardID: boardID, reason: "notification show") { _ in wait }
        }
        if let result = unreadResults(boardID: boardID).last {
            return showResult(result)
        }
        let card: (island: String?, open: Bool)? =
            AgentRunStore.shared.session(board: boardID).map { ($0.islandID, !$0.openQuestions.isEmpty) }
            ?? BrainstormStore.shared.session(board: boardID).map { ($0.islandID, !$0.openQuestions.isEmpty) }
        guard let card, let island = card.island else { return }
        show(boardID: boardID, reason: "notification show") { _ in
            Address(surface: island, part: card.open ? "p_questions" : nil)
        }
    }

    /// Oldest first: the board's finished and failed tasks the person has not shown or closed.
    func unreadResults(boardID: UUID) -> [SessionNotification] {
        manager.notifications.unresolved(for: boardID).filter { $0.kind == .completion || $0.kind == .error }
    }

    /// The board card's Close, and the first step of Show: the person has opened it.
    func closeResult(_ result: SessionNotification) {
        manager.notifications.dismiss(result.id)
        guard let runID = result.runID, let op = TurnRecords.record(boundTo: runID)?.op else { return }
        TurnRecords.delivered(op: op, how: .opened)
    }

    /// The board card's and the banner's Show: opens the board at the island the result landed in.
    func showResult(_ result: SessionNotification) {
        closeResult(result)
        guard let boardID = result.boardID else { return }
        manager.selectedSessionID = boardID.uuidString
        guard let runID = result.runID else { return }
        let islands = resultIslands(boardID: boardID, runID: runID)
        show(boardID: boardID, reason: "result show") { coordinator in
            islands.first { coordinator.document[$0]?.island != nil }.map { Address(surface: $0) }
        }
    }

    /// The result's island while it is on the board; nil hides Show.
    func resultIsland(boardID: UUID, runID: UUID?) -> String? {
        guard let runID, let document = canvasRegistry.coordinator(for: boardID)?.document else { return nil }
        return resultIslands(boardID: boardID, runID: runID).first { document[$0]?.island != nil }
    }

    /// The islands the run's session produced, newest first, then the run's working island.
    private func resultIslands(boardID: UUID, runID: UUID) -> [String] {
        let produced = manager.boards.first { $0.id == boardID }?.session(ofRun: runID)?.islands ?? []
        let working = manager.lookups.runs.first { $0.id == runID }.map(WorkRun.workingIslandID(for:))
            ?? WorkRun.workingIslandID(runID: runID)
        return produced.reversed() + [working]
    }

    /// Waits for the board's screen, which registers and lays out after the selection changes.
    private func show(boardID: UUID, reason: String,
                      address: @escaping @MainActor (BoardCanvasCoordinator) -> Address?) {
        Task { @MainActor [weak self] in
            for _ in 0..<30 {
                if let coordinator = self?.canvasRegistry.coordinator(for: boardID),
                   coordinator.canvas.viewportSize != .zero {
                    guard let target = address(coordinator) else {
                        return Self.trace("\(reason) found nothing to show board=\(boardID.uuidString.prefix(8))")
                    }
                    coordinator.showRequested(target, reason: reason)
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            Self.trace("\(reason) gave up board=\(boardID.uuidString.prefix(8)) reason=board did not open")
        }
    }
}

extension AppModel: ConsentHost {
    /// Only questions come here.
    func postSystemNotification(_ plan: SystemNotification.Plan) {
        let board = plan.userInfo[SystemNotification.sessionIDKey].flatMap(UUID.init(uuidString:))
        guard voice.delivery(for: .needsYou, boardID: board).banner else { return }
        systemNotifier.post(plan)
    }

    func withdrawSystemNotification(identifier: String) {
        systemNotifier.withdraw(identifier: identifier)
    }

    func withdrawBanner(id: SessionNotification.ID) {}

    func sendConsentToIsland(_ message: ConsentIslandMessage, boardID: UUID, islandID: String) {
        guard let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        switch message {
        case let .decision(id, question, options, typed, multiSelect):
            coordinator.host(for: islandID).send(.decision(id: id, question: question, options: options,
                                                           typed: typed, multiSelect: multiSelect))
        case let .closeDecision(id):
            coordinator.host(for: islandID).send(.closeDecision(id: id))
        }
    }
}

extension VoiceModel: ConsentVoice {}

extension VoiceModel: ReportVoice {}

extension VoiceModel: VoiceSeams, SessionVoice, SessionClickTurns, WalkSpeaking, SpeechState {
    func takeTypedTurn(_ text: String, session: AgentSession, repoPath: String) async {
        _ = await sendTypedTurn(text, session: session, repoPath: repoPath, source: .typed)
    }
}

extension AppModel: TransferRecording {}

extension VoiceModel: LoopNarrationVoice {
    func speakIslandLine(_ spoken: String) async { await announceIslandLine(spoken) }
    func waitForSpeechPause(owner: String) async { await waitForSpeakerPause(owner: owner) }
    func waitForAnswerHeard(owner: String) async -> (started: Bool, waitedMs: Int) {
        await waitForAnswerHeardOnSpeaker(owner: owner)
    }
    func walkStopped() async { await walkEnded() }
    /// Waits for the next gap after the walk itself (`releaseWalkOfferAtGap`).
    func offerWaysDeeper(boardID: UUID, context: String) async {
        announceMilestone(boardID: boardID, context: context, walkOffer: true)
        await releaseWalkOfferAtGap()
    }
}
