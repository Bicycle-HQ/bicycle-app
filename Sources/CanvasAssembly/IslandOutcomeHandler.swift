import Base
import Runtime
import Compose
import Stage
import Work
import Foundation

/// What a run's events and an island's outcome reach in the app. `AppModel` implements it.
@MainActor
package protocol IslandOutcomeHost: AnyObject {
    func recordTransfer(lane: DebugLineLane, source: String, destination: String, fields: [(String, String)])
    func noteJob(_ jobID: UUID, startedBy run: WorkRun)
    /// True when the run was quietly cancelled; removes it.
    func takeQuietCancel(_ runID: UUID) -> Bool
    func takeReroutedDestination(_ runID: UUID) -> String?
    func announceLookupCancelled(_ run: WorkRun, reroutedTo: String?) async
    /// For the diff hand-off the run's skill contract names.
    func workRunStarted(_ run: WorkRun)
    func workRunAnswered(_ run: WorkRun, answer: LookupAnswer)
}

extension IslandOutcomeHost {
    package func workRunStarted(_ run: WorkRun) {}
    package func workRunAnswered(_ run: WorkRun, answer: LookupAnswer) {}
}

@MainActor
package protocol IslandReports: AnyObject {
    func agentReport(for run: WorkRun, answer: LookupAnswer) -> Decide.Report
    func deliverLookupAnswer(_ run: WorkRun, answer: LookupAnswer, report: Decide.Report, line: String?)
    func deliverLookupFailure(_ run: WorkRun, reason: String)
    func deliverAuthoringLanded(_ job: AuthoringCoordinator.Job, line: String?)
    /// Said when its loop ends with no later answer.
    func deliverHeldIterationLine(_ run: WorkRun, report: Decide.Report, line: String)
    func deliverHeldSummary(_ sentence: String, job: AuthoringCoordinator.Job)
    func deliverAuthoringFailure(_ job: AuthoringCoordinator.Job, reason: String)
    func deliverDeepCheckFailure(_ run: WorkRun, reason: String, unchecked: [String], kept: Bool)
}

extension IslandReports {
    package func deliverHeldIterationLine(_ run: WorkRun, report: Decide.Report, line: String) {}
    package func deliverDeepCheckFailure(_ run: WorkRun, reason: String, unchecked: [String], kept: Bool) {
        deliverLookupFailure(run, reason: reason)
    }
}

@MainActor
package protocol NarratedLoops: AnyObject {
    var narratingLoop: (boardID: UUID, islandID: String, statementID: String, generation: UInt64, document: String?)? { get }
    func holdNarratedLoop(reason: LoopIsland.HoldReason, islandID: String?, statementID: String?,
                          generation: UInt64?) async
}

extension LoopNarrator: NarratedLoops {}

/// In `CanvasAssembly` because the bodies reach Work, Compose and Stage together.
@MainActor
package final class IslandOutcomeHandler: RunEventObserver, IslandOutcomeObserver {
    package weak var host: (any IslandOutcomeHost)?
    private let manager: SessionManager
    private let workingIslands: WorkingIslandDriver
    private let registry: CanvasCoordinatorRegistry
    private let previewHandoffs: PreviewHandoffDriver
    private let followUps: FollowUpDriver
    private let reportStore: ReportStore
    private let loops: any NarratedLoops
    private let reports: any IslandReports
    private var previewPermissions: Set<UUID> = []
    /// Set at launch; the app offers a button that runs `claude auth login`.
    package var claudeSignInNeeded: ((String) -> Void)?
    /// Writes the chat reply for a result nothing on the board shows. Set at launch.
    package var chatReplies: ResultChatReplyWriter?
    /// Iterations say nothing aloud until the last.
    package weak var iterations: IterationLoop? {
        didSet { iterations?.onEnd = { [weak self] taskID, spoken in self?.iterationLoopEnded(taskID, spoken: spoken) } }
    }
    /// Steps say nothing aloud until the workflow ends.
    package weak var workflows: WorkflowRunner? {
        didSet {
            workflows?.onEnd = { [weak self] workflowID, spoken in self?.workflowEnded(workflowID, spoken: spoken) }
        }
    }
    /// Waits for the island the last step's answer is still being written into; said ahead of its line, or with the step's failure notice.
    private var workflowEndings: [UUID: (sentence: String, run: WorkRun, report: Decide.Report)] = [:]
    /// Jobs whose landing says nothing aloud.
    private var silentJobs: Set<UUID> = []
    private var heldIterations: [UUID: (run: WorkRun, report: Decide.Report, job: UUID?)] = [:]
    /// Runs whose answer an authoring job is writing; delivered when it lands.
    private var landing: [UUID: [UUID]] = [:]
    /// The board agent's answers to an island writer's question, by island; said when the answer lands there.
    private var writerAnswers: [String: (run: WorkRun, answer: LookupAnswer)] = [:]
    /// A run started before this moment was restored after a quit; its answer shows on the board without a spoken line.
    private let launchedAt = Date()

    /// One spoken line per answer; the rule lives in `AnswerAnnouncement` where a test can reach it.
    package var answerAnnouncements = AnswerAnnouncement()
    /// Failed if the job fails; removed once the island shows its first content.
    package var pendingVisuals: [String: PendingVisual] = [:]

    package init(manager: SessionManager, workingIslands: WorkingIslandDriver,
                 registry: CanvasCoordinatorRegistry, previewHandoffs: PreviewHandoffDriver,
                 followUps: FollowUpDriver, reportStore: ReportStore, loops: any NarratedLoops,
                 reports: any IslandReports) {
        self.manager = manager
        self.workingIslands = workingIslands
        self.registry = registry
        self.previewHandoffs = previewHandoffs
        self.followUps = followUps
        self.reportStore = reportStore
        self.loops = loops
        self.reports = reports
    }

    // MARK: - Run events

    package func runEvent(_ event: RunEvent) {
        switch event {
        case let .started(run): lookupStarted(run)
        case let .agent(run, event): lookupEvent(run, event)
        case let .answered(run, answer): lookupAnswered(run, answer)
        case let .failed(run, reason): lookupFailed(run, reason)
        case let .cancelled(run): lookupCancelled(run)
        }
    }

    private func lookupStarted(_ run: WorkRun) {
        guard WorkingIslandDriver.drivesIslands(run) else { return }
        if run.result.card != nil {
            Trace.line("working island: none run=\(run.id.uuidString.lowercased().prefix(8)) reason=its card shows it")
        } else {
            self.workingIslands.runStarted(run)
        }
        self.host?.workRunStarted(run)
    }

    private func lookupEvent(_ run: WorkRun, _ event: AgentStreamEvent) {
        self.followUps.deepRunEvent(run, event)
        // An island shown on demand (Show) streams too.
        guard WorkingIslandDriver.drivesIslands(run) || self.workingIslands.isTracking(run.id) else { return }
        self.workingIslands.event(run, event)
    }

    /// Delivers every answer held while this board was closed or Bicycle quit. Call once its surface is registered.
    package func boardOpened(_ boardID: UUID) {
        workingIslands.restore(boardID: boardID)
        // Only the turns' open waits matter yet; later steps read them.
        TurnRecords.restore(boardID: boardID)
        // A question an agent asked comes back on its island, as part of its run's state.
        manager.lookups.reshowQuestions(boardID: boardID)
        let writing = Set(landing.values.joined())
        let held = manager.lookups.undelivered(boardID: boardID).filter { !writing.contains($0.run.id) }
        guard !held.isEmpty else { return }
        Trace.line("answers landing on open board=\(boardID.uuidString.prefix(8)) count=\(held.count)")
        for (run, answer) in held { deliver(run, answer) }
    }

    /// A job's run is delivered when it lands; with no job, now.
    private func delivered(_ run: WorkRun, job: AuthoringCoordinator.Job?) {
        if let job {
            landing[job.id, default: []].append(run.id)
        } else {
            manager.lookups.markDelivered(run.id)
        }
    }

    private func landed(_ job: AuthoringCoordinator.Job, island: Bool = true) {
        for runID in landing.removeValue(forKey: job.id) ?? [] {
            manager.lookups.markDelivered(runID)
            if island { manager.recordIsland(job.islandID, producedBy: runID) }
        }
    }

    private func lookupAnswered(_ run: WorkRun, _ answer: LookupAnswer) {
        if WorkingIslandDriver.drivesIslands(run), !ChatReplayBoards.shared.isScriptJob(run.id) {
            // A chat replay's recorded answer is not a finished task.
            if !ChatReplayBoards.shared.isReplaying(run.scope.boardID) {
                self.manager.notifications.post(sessionLabel: notificationLabel(run), kind: .completion,
                                                detail: answer.spoken, boardID: run.scope.boardID, runID: run.id)
            }
            host?.recordTransfer(lane: .authoring, source: "Background agent", destination: "Authoring agent",
                                 fields: Self.backgroundAnswerFields(run: run, answer: answer))
            host?.workRunAnswered(run, answer: answer)
        }
        deliver(run, answer)
    }

    /// The one delivery of a run's answer, to where its note says. Held whole while its board is closed.
    private func deliver(_ run: WorkRun, _ answer: LookupAnswer) {
        if run.purpose == .author {
            manager.lookups.markDelivered(run.id)
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "to_the_author"])
            if let island = run.result.amends?.surface { writerAnswers[island] = (run, answer) }
            return
        }
        if let boardID = run.scope.boardID, registry.coordinator(for: boardID) == nil {
            self.workingIslands.recordEnd(run, spoken: answer.spoken)
            Trace.line("answer held run=\(run.id.uuidString.lowercased().prefix(8))"
                       + " board=\(boardID.uuidString.prefix(8)) reason=board closed")
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "held_until_board_opens"])
            return
        }
        // The guide tour's script job: its answer is replay JSON, not something to author or announce.
        if ChatReplayBoards.shared.isScriptJob(run.id) {
            manager.lookups.markDelivered(run.id)
            Trace.line("chat replay script job answered run=\(run.id.uuidString.lowercased())"
                       + " chars=\(answer.detail.count): not authored, not announced")
            // The replay can be ready before the answer comes; the card keeps the tour's status line.
            self.workingIslands.runFinished(run, spoken: ChatReplayBoards.shared.scriptJobHeadline
                                                ?? ChatReplayBoards.buildingLine, failure: nil)
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "replay_script"])
            return
        }
        guard let host = self.host else {
            self.workingIslands.runFinished(run, spoken: answer.spoken, failure: nil)
            TurnLedger.markRun(run.id, .failed, reason: "result_dropped_no_host")
            return
        }
        let preview = self.previewHandoffs.handoff(answer, from: run)
        previewOutcome(preview, run: run, answer: answer)
        let answer = Self.answerWithPreviewStatus(answer, outcome: preview)
        let job: AuthoringCoordinator.Job?
        if let card = run.result.card {
            // The working card, if Show opened one, points to the card's Found section.
            self.workingIslands.runFinished(run, spoken: answer.spoken, failure: nil,
                                            answerOn: Address(surface: card, part: AgentRunIsland.foundPart))
            job = nil
        } else {
            self.workingIslands.runFinished(run, spoken: answer.spoken, failure: nil, authorFollows: true)
            job = self.followUps.lookupAnswered(run, answer: answer)
        }
        delivered(run, job: job)
        let report = self.reports.agentReport(for: run, answer: answer)
        let shownOnBoard = job != nil || run.result.card != nil || preview.showsIsland
        if let job {
            host.noteJob(job.id, startedBy: run)
            self.reportStore.hold(report, forJob: job.id, typed: run.lane == .typed)
        }
        // The skill owns its run's spoken line; a phase ending before the skill's stop says nothing.
        if let skillRun = PresentationSkillRegistry.shared.skillRun(forRun: run.id), !skillRun.speaksAtStop {
            Trace.line("skill run stop silent run=\(run.id.uuidString.lowercased().prefix(8))"
                       + " phase=\(skillRun.phase) skill=\(skillRun.subject.skill) reason=not done")
            deliverAnswer(run, answer, report: report, shownOnBoard: shownOnBoard, line: nil)
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "silent_skill_phase"])
            return
        }
        let decision = self.answerAnnouncements.lookupAnswered(
            run: run.id.uuidString.lowercased(),
            spoken: report.notice,
            authoringJob: job?.id.uuidString
        )
        Trace.line(decision.trace)
        if run.startedAt < launchedAt {
            if let job { silentJobs.insert(job.id) }
            Trace.line("answer from before launch silent run=\(run.id.uuidString.lowercased().prefix(8))")
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "on_board_from_before_launch"])
            deliverAnswer(run, answer, report: report, shownOnBoard: shownOnBoard, line: nil)
            return
        }
        // A mid-loop iteration is on the board and notified; only its spoken line waits.
        if self.iterations?.isMidLoop(after: run) == true {
            if let job { silentJobs.insert(job.id) }
            heldIterations[run.taskID] = (run, report, job?.id)
            Trace.line("iteration loop spoken held run=\(run.id.uuidString.lowercased())")
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "held_for_iteration_loop"])
            deliverAnswer(run, answer, report: report, shownOnBoard: shownOnBoard, line: nil)
            return
        }
        // Each workflow step holds its line; the last one held is said when the workflow ends.
        if let workflowID = self.workflows?.heldLineKey(after: run) {
            if let job { silentJobs.insert(job.id) }
            heldIterations[workflowID] = (run, report, job?.id)
            Trace.line("workflow spoken held run=\(run.id.uuidString.lowercased())")
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "held_for_workflow"])
            deliverAnswer(run, answer, report: report, shownOnBoard: shownOnBoard, line: nil)
            return
        }
        // No line means the island carries the result.
        if decision.line == nil, job == nil {
            TurnLedger.markRun(run.id, .failed, reason: "result_not_spoken_no_line_no_island")
        } else if decision.line == nil {
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "island_job_says_it"])
        } else {
            TurnLedger.note(TurnLedger.run(run.id)?.op, TurnLedger.run(run.id)?.part ?? "deep_run",
                            event: "line_handed_to_voice")
        }
        deliverAnswer(run, answer, report: report, shownOnBoard: shownOnBoard, line: decision.line)
    }

    /// A result nothing on the board shows gets a written chat reply first; the agent's report if that fails.
    private func deliverAnswer(_ run: WorkRun, _ answer: LookupAnswer, report: Decide.Report, shownOnBoard: Bool,
                               line: String?) {
        guard !shownOnBoard, let chatReplies else {
            reports.deliverLookupAnswer(run, answer: answer, report: report, line: line)
            return
        }
        Task { @MainActor in
            var answer = answer
            answer.chatReply = await chatReplies.write(request: run.requestBrief, report: answer.detail)
            Trace.line("result chat reply run=\(run.id.uuidString.lowercased().prefix(8))"
                       + " written=\(answer.chatReply != nil)")
            self.reports.deliverLookupAnswer(run, answer: answer, report: report, line: line)
        }
    }

    /// The held line is said only when the loop ended without a later spoken answer (Skip at the last iteration, Stop).
    private func iterationLoopEnded(_ taskID: UUID, spoken: Bool?) {
        guard let held = heldIterations.removeValue(forKey: taskID), spoken == false else { return }
        if let job = held.job, silentJobs.remove(job) != nil {
            Trace.line("iteration loop spoken released to job=\(job.uuidString.lowercased())")
            return
        }
        Trace.line("iteration loop spoken held line said run=\(held.run.id.uuidString.lowercased())")
        self.reports.deliverHeldIterationLine(held.run, report: held.report, line: held.report.notice)
    }

    /// Says one sentence on how it ended, then the last held step line. Silent for a removed board (`spoken == nil`).
    private func workflowEnded(_ workflowID: UUID, spoken: Bool?) {
        let held = heldIterations.removeValue(forKey: workflowID)
        guard spoken == false else { return }
        guard let held else {
            Trace.line("workflow ended with no held step line id=\(workflowID.uuidString.lowercased())")
            workflows?.announceEnding()
            return
        }
        let ending = workflows.flatMap { runner in
            runner.outcome.map { $0.sentence(name: runner.plan?.name ?? "") }
        }
        if let job = held.job, silentJobs.remove(job) != nil {
            if let ending { workflowEndings[job] = (ending, held.run, held.report) }
            Trace.line("workflow spoken released to job=\(job.uuidString.lowercased())")
            return
        }
        let line = [ending, held.report.notice].compactMap { $0 }.joined(separator: " ")
        Trace.line("workflow spoken held line said run=\(held.run.id.uuidString.lowercased())")
        self.reports.deliverHeldIterationLine(held.run, report: held.report, line: line)
    }

    /// A refused or failed preview keeps the error notification.
    private func previewOutcome(_ outcome: PreviewHandoffDriver.Outcome, run: WorkRun, answer: LookupAnswer) {
        let label = "Preview — " + notificationLabel(run)
        switch outcome {
        case let .rejected(message), let .unavailable(message):
            self.manager.notifications.post(sessionLabel: label, kind: .error, detail: message, boardID: run.scope.boardID)
        case let .registered(islandID), let .updated(islandID):
            if let boardID = run.scope.boardID {
                self.registry.coordinator(for: boardID)?.canvas.reveal(islandID)
            }
        case let .needsConsent(command, folder):
            guard previewPermissions.insert(run.id).inserted else { return }
            let source = PermissionBroker.Source(
                boardName: boardName(run) ?? "Preview",
                sessionID: run.sessionID, cwd: folder, briefExcerpt: String(run.result.name.prefix(48)),
                token: run.id.uuidString.lowercased())
            let request = PermissionRequest(
                requestID: "preview-\(run.id.uuidString.lowercased())", toolName: "Bash", displayName: "Bash",
                input: JSONObject(["command": command]), description: command, suggestions: [],
                toolUseID: "preview-\(run.id.uuidString.lowercased())")
            // Scheduled after the lookup's close hook cancels the child's permissions; this question belongs to Canvas.
            Task { @MainActor [weak self] in
                guard let self else { return }
                let decision = await self.manager.permissions.ask(request, from: source)
                self.previewPermissions.remove(run.id)
                switch decision {
                case .allow, .allowWithSuggestion, .answered:
                    self.previewOutcome(self.previewHandoffs.handoffApproved(answer, from: run), run: run, answer: answer)
                case .deny:
                    self.manager.notifications.post(sessionLabel: label, kind: .completion,
                                                    detail: "Preview not started.", boardID: run.scope.boardID)
                }
            }
        case .ignored:
            break
        }
    }

    /// The agent's recipe is not proof a server runs; Canvas's handoff status governs the report.
    private static func answerWithPreviewStatus(_ answer: LookupAnswer, outcome: PreviewHandoffDriver.Outcome) -> LookupAnswer {
        let status: String
        switch outcome {
        case .needsConsent: status = "Preview not started. Allow the server command to open it."
        case .registered, .updated: status = "Preview server started. The page is loading on the board."
        case let .rejected(reason), let .unavailable(reason): status = "Preview not started. " + reason
        case .ignored: return answer
        }
        var report = answer.report
        report.notice = status
        return LookupAnswer(spoken: status,
            detail: "Bicycle preview status: " + status + "\nThe agent supplied a serve recipe; it did not start or verify the server.\n\nAgent artifact notes (any runtime claims are superseded by Bicycle status):\n" + answer.detail,
            costUSD: answer.costUSD, sessionID: answer.sessionID, facts: answer.facts,
            records: answer.records, terms: answer.terms, debrief: answer.debrief, units: answer.units, media: answer.media,
            preview: answer.preview, recipe: answer.recipe, mode: answer.mode, promise: answer.promise,
            usualAnswer: answer.usualAnswer, followUps: answer.followUps, memories: answer.memories, report: report,
            verdict: answer.verdict)
    }

    private func lookupFailed(_ run: WorkRun, _ reason: String) {
        guard WorkingIslandDriver.drivesIslands(run) else { return }
        // Every step is already in the steps file, so the replay does not depend on this run.
        if ChatReplayBoards.shared.isScriptJob(run.id), ChatReplayBoards.shared.scriptStreamComplete(run.id) {
            Trace.line("chat replay script job failed after its stream was complete run="
                       + "\(run.id.uuidString.lowercased()): replay unaffected, not announced")
            self.workingIslands.runFinished(run, spoken: ChatReplayBoards.shared.scriptJobHeadline
                                                ?? ChatReplayBoards.readyLine, failure: nil)
            return
        }
        if !ChatReplayBoards.shared.isReplaying(run.scope.boardID) {
            if Self.needsClaudeSignIn(reason), let signIn = claudeSignInNeeded {
                Trace.line("run failed: Claude sign-in needed run=\(run.id.uuidString.lowercased().prefix(8))")
                signIn(notificationLabel(run))
            } else {
                self.manager.notifications.post(sessionLabel: notificationLabel(run), kind: .error,
                                                boardID: run.scope.boardID, runID: run.id)
            }
        }
        self.workingIslands.runFinished(run, spoken: nil, failure: reason)
        // A deep check keeps what it wrote; the voice says once what it did not check.
        if let unchecked = self.followUps.deepRunFailed(run, reason: reason) {
            self.reports.deliverDeepCheckFailure(run, reason: reason, unchecked: unchecked,
                                                 kept: self.followUps.keptFindings(of: run.id))
            return
        }
        self.reports.deliverLookupFailure(run, reason: reason)
    }

    private func boardName(_ run: WorkRun) -> String? {
        run.scope.boardID.flatMap { id in manager.boards.first { $0.id == id }?.name }
    }

    /// "<board>: <run>" for every notification about a run; the board alone when the run has no name.
    private func notificationLabel(_ run: WorkRun) -> String {
        [boardName(run) ?? "", String(run.result.name.prefix(48))].filter { !$0.isEmpty }.joined(separator: ": ")
    }

    package static func needsClaudeSignIn(_ reason: String) -> Bool {
        let text = reason.lowercased()
        return text.contains("failed to authenticate")
            || text.contains("oauth session expired")
            || text.contains("oauth token has expired")
            || text.contains("not logged in")
            || text.contains("please run /login")
    }

    static func keepsLoop(_ id: String, from old: String?, to new: String?) -> Bool {
        guard let old, let new, let line = LoopNarrator.statementLine(id, in: old) else { return false }
        return LoopNarrator.statementLine(id, in: new) == line
    }

    private func lookupCancelled(_ run: WorkRun) {
        // A stopped deep check keeps its fields; the cancel's line is the spoken one.
        _ = self.followUps.deepRunFailed(run, reason: "cancelled")
        guard WorkingIslandDriver.drivesIslands(run) else { return }
        self.workingIslands.runFinished(run, spoken: nil, failure: "cancelled")
        guard let host = self.host else { return }
        // The index answered first; nothing to say.
        if host.takeQuietCancel(run.id) { return }
        let reroutedTo = host.takeReroutedDestination(run.id)
        Task { await host.announceLookupCancelled(run, reroutedTo: reroutedTo) }
    }

    // MARK: - Island outcomes

    package func islandOutcome(_ outcome: IslandOutcome) {
        switch outcome {
        case let .landed(landing): authoringLanded(landing.job, landing.outcome)
        case let .failed(failure): authoringFailed(failure.job, failure.reason)
        case let .needsAnswered(landing): writerQuestionAnswered(landing.job)
        }
    }

    /// The writer's question is answered on its island: one short line says what the agent found.
    private func writerQuestionAnswered(_ job: AuthoringCoordinator.Job) {
        guard let held = writerAnswers.removeValue(forKey: job.islandID) else { return }
        guard held.run.startedAt >= launchedAt else {
            Trace.line("answer from before launch silent run=\(held.run.id.uuidString.lowercased().prefix(8))")
            return
        }
        let found = ReportBuilder.firstSentence(held.answer.spoken.isEmpty ? held.answer.detail : held.answer.spoken)
        guard !found.isEmpty else { return }
        self.reports.deliverAuthoringLanded(job, line: "The agent found it: \(found)")
    }

    private func authoringLanded(_ job: AuthoringCoordinator.Job, _ outcome: AuthoringRunner.Outcome) {
        landed(job)
        // A rewrite that already used the answer says its own line.
        writerAnswers[job.islandID] = nil
        guard self.host != nil else { return }
        // A replacement reusing the Loop's id is a new story: hold the old narration. An unchanged Loop statement keeps playing.
        let current = registry.coordinator(for: job.boardID)?.document[job.islandID]?.island?.document?.text
        if let active = loops.narratingLoop,
           LoopIsland.replacementInvalidatesNarration(
            activeBoardID: active.boardID, activeIslandID: active.islandID,
            replacementBoardID: job.boardID, replacementIslandID: job.islandID
           ),
           !Self.keepsLoop(active.statementID, from: active.document, to: current) {
            let generation = active.generation
            Task {
                await self.loops.holdNarratedLoop(
                    reason: .replaced, islandID: active.islandID,
                    statementID: active.statementID, generation: generation)
            }
        }
        // The document's line replaces the look-up's. `closedByAgent` is on the `Amendment`, so it is read off the landed document.
        let closed = AnswerAnnouncement.closedByAgent(
            in: self.registry.coordinator(for: job.boardID)?.document[job.islandID]?.island?.document,
            forJob: job.id.uuidString
        )
        // A job a turn started speaks only when that turn's writer owns the spoken line; background work speaks.
        let voiceSaid = TurnRecords.record(boundTo: job.id).map { !$0.writerAnswers } ?? false
        let decision = self.answerAnnouncements.authoringLanded(
            job: job.id.uuidString, spoken: outcome.spoken, closed: closed, voiceSaid: voiceSaid)
        // A loop island is silent on landing; its sentence plays at the speaker button. Silent landings still release a typed job's entry.
        let isLoop = LoopIsland.containsLoop(outcome.text)
        if isLoop {
            Trace.line("authoring spoken held id=\(job.islandID) reason=loop")
        } else {
            Trace.line(decision.trace)
        }
        var line = AnswerAnnouncement.landedLine(decision: decision, spoken: outcome.spoken, isLoop: isLoop)
        if silentJobs.remove(job.id) != nil {
            Trace.line("iteration loop spoken held id=\(job.islandID)")
            self.reports.deliverAuthoringLanded(job, line: nil)
            return
        }
        // The workflow ended while this island was written; how it ended is said first.
        if let ending = workflowEndings.removeValue(forKey: job.id) {
            line = [ending.sentence, line].compactMap { $0 }.joined(separator: " ")
        }
        // A part the person asked for and still missing after repair is said once, unless a skill's deep run is still filling it.
        let skills = PresentationSkillRegistry.shared
        let deepPending = skills.skillIsland(board: job.boardID) == job.islandID
            && !skills.deepRunsWorking(board: job.boardID).isEmpty
        if let missing = job.missingParts, deepPending {
            Trace.line("[canvas island-plan] check held id=\(job.islandID) reason=deep run still filling"
                       + " missing=\(MandatoryParts.line(missing))")
        } else if let missing = job.missingParts {
            let said = MandatoryParts.line(missing)
            Trace.line("[canvas island-plan] check spoken id=\(job.islandID) line=\(said)")
            line = [line, said].compactMap { $0 }.joined(separator: " ")
        }
        self.reports.deliverAuthoringLanded(job, line: line)
    }

    private func authoringFailed(_ job: AuthoringCoordinator.Job, _ reason: String) {
        // The failure is shown on the board; landing it again at the next open would fail the same way.
        landed(job, island: false)
        self.pendingVisuals.removeValue(forKey: job.islandID)?.fail("island failed")
        guard self.host != nil else { return }
        // The island the workflow's last line waited on failed; say the ending and the step's notice instead.
        if let ending = workflowEndings.removeValue(forKey: job.id) {
            _ = self.answerAnnouncements.authoringFailed(job: job.id.uuidString)
            self.reports.deliverAuthoringLanded(job, line: nil)
            self.reports.deliverHeldIterationLine(ending.run, report: ending.report,
                                                  line: ending.sentence + " " + ending.report.notice)
            return
        }
        // A failed iteration island says nothing; the next iteration is already running.
        if silentJobs.remove(job.id) != nil {
            _ = self.answerAnnouncements.authoringFailed(job: job.id.uuidString)
            self.reports.deliverAuthoringLanded(job, line: nil)
            return
        }
        // Release the held summary: it is the answer asked for, and the failure is already shown.
        if let released = self.answerAnnouncements.authoringFailed(job: job.id.uuidString),
           let sentence = released.line {
            Trace.line(released.trace)
            self.reports.deliverHeldSummary(sentence, job: job)
            return
        }
        self.reports.deliverAuthoringFailure(job, reason: reason)
    }

    // MARK: - Debug fields

    package static func backgroundAnswerFields(
        run: WorkRun, answer: LookupAnswer
    ) -> [(String, String)] {
        [
            ("run.id", run.id.uuidString.lowercased()),
            ("run.sessionID", run.sessionID),
            ("run.parentSessionID", run.parentSessionID ?? "—"),
            ("run.resumeID", run.resumeID ?? "—"),
            ("run.cwd", run.cwd),
            ("run.verb", run.verb.rawValue),
            ("run.scope", String(describing: run.scope)),
            ("run.purpose", run.purpose.rawValue),
            ("run.brief", run.brief),
            ("run.originIslandID", run.originIslandID ?? "—"),
            ("run.result", String(describing: run.result)),
            ("run.reader", run.reader ?? "—"),
            ("run.form", run.form.map(String.init(describing:)) ?? "—"),
            ("run.said", run.said ?? "—"),
            ("answer.spoken", answer.spoken),
            ("answer.detail", answer.detail),
            ("answer.costUSD", answer.costUSD.map { String($0) } ?? "—"),
            ("answer.sessionID", answer.sessionID ?? "—"),
            ("answer.facts", answer.facts),
            ("answer.records", answer.records),
            ("answer.terms", String(describing: answer.terms)),
            ("answer.debrief", answer.debrief.map(String.init(describing:)) ?? "—"),
            // One report per run: these counts are what a reader checks first; the full debrief above is clipped.
            ("answer.units.count", String(answer.units.count)),
            ("answer.debrief.sections",
             answer.debrief.map { $0.sectionsPresent.joined(separator: ", ") } ?? "—"),
            ("answer.debrief.decisions", answer.debrief.map { String($0.decisions.count) } ?? "—"),
            ("answer.units", String(describing: answer.units))
        ]
    }
}

extension IslandOutcomeHandler: VoiceTurnIslandOutcomes {
    package func holdVisual(_ visual: PendingVisual, islandID: String) { pendingVisuals[islandID] = visual }

    package func releaseVisual(islandID: String) { pendingVisuals.removeValue(forKey: islandID) }
}
