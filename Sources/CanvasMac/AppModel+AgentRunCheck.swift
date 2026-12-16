import Base
import Decide
import Foundation
import Work

// Builder check: one silent read-only run reads the brief as a builder would. It never moves the run back and a send never waits for it;
// after the send, findings go to the agent as notes, never to the person.

extension AppModel {

    func startAgentRunBuilderCheckIfDue(boardID: UUID) {
        guard let session = AgentRunStore.shared.session(board: boardID), session.isLive, session.planReady,
              !session.planFailed, session.phase == .shape || session.phase == .dispatch,
              session.builderCheck.status == .none, !session.waiting, let pack = agentRunPack else { return }
        if session.question(QuestionLoop.newAppID)?.isOpen == true {
            Self.trace("agent run builder check waiting board=\(boardID.uuidString.prefix(8)) reason=empty-folder")
            return
        }
        // Never in the default workspace; the loop asks for the folder first.
        guard let board = manager.boards.first(where: { $0.id == boardID }), !manager.hasNoProject(boardID: boardID) else {
            Self.trace("agent run builder check waiting board=\(boardID.uuidString.prefix(8)) reason=no-project")
            return
        }
        let job = pack.presentation.job("builder_check", filling: ["brief": session.briefMarkdown, "max": "5",
                                                                   "folder": board.cwd])
        guard let job, let run = loopLookUp(job, words: session.request, boardID: boardID) else {
            AgentRunStore.shared.update(board: boardID, only: session.id) { run in
                run.builderCheck.ended = .failed
                run.builderCheck.reason = "not started"
            }
            Self.trace("agent run builder check failed board=\(boardID.uuidString.prefix(8)) reason=not started"
                       + " theirs=0 minor=0")
            renderAgentRunIsland(boardID: boardID)
            return
        }
        AgentRunStore.shared.update(board: boardID, only: session.id) { agentRun in
            agentRun.builderCheck.runID = run.id
            agentRun.builderCheck.taskID = run.taskID
            agentRun.builderCheck.startedAt = Date()
        }
        Self.trace("agent run builder check started board=\(boardID.uuidString.prefix(8)) run=\(run.id.uuidString.prefix(8))"
                   + " brief=\(session.briefMarkdown.count)ch purpose=author read_only=yes")
        renderAgentRunIsland(boardID: boardID)
        let sessionID = session.id
        let runID = run.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(AgentRunSession.builderCheckLimit))
            guard let self else { return }
            var timedOut = false
            AgentRunStore.shared.update(board: boardID, only: sessionID) { agentRun in
                guard agentRun.builderCheck.isOpen, agentRun.builderCheck.runID == runID else { return }
                agentRun.builderCheck.ended = .timedOut
                agentRun.builderCheck.reason = "took longer than \(Int(AgentRunSession.builderCheckLimit)) s"
                timedOut = true
            }
            guard timedOut else { return }
            self.manager.lookups.cancel(runID)
            Self.trace("agent run builder check failed board=\(boardID.uuidString.prefix(8)) reason=timeout"
                       + " theirs=0 minor=0")
            self.renderAgentRunIsland(boardID: boardID)
        }
    }

    func agentRunBuilderCheckEvent(_ event: RunEvent) -> Bool {
        let run: WorkRun
        switch event {
        case let .started(r), let .agent(r, _), let .answered(r, _), let .failed(r, _), let .cancelled(r): run = r
        }
        guard let boardID = run.scope.boardID, let session = AgentRunStore.shared.session(board: boardID),
              session.builderCheck.taskID == run.taskID else { return false }
        let reply: String?
        switch event {
        case .started, .agent: return true
        case let .answered(_, answer): reply = answer.detail.isEmpty ? answer.spoken : answer.detail
        case .failed, .cancelled: reply = nil
        }
        guard session.builderCheck.isOpen else { return true }
        let found = reply.flatMap(AgentRunSession.builderQuestions(in:))
        var counts = (theirs: 0, minor: 0, answered: 0)
        var notes: String?
        var asksNow = false
        let updated = AgentRunStore.shared.update(board: boardID, only: session.id) { agentRun in
            guard agentRun.builderCheck.isOpen else { return }
            guard let found else {
                agentRun.builderCheck.ended = .failed
                agentRun.builderCheck.reason = reply == nil ? "the run ended with no answer" : "not JSON"
                return
            }
            agentRun.builderCheck.ended = .landed
            // Already sent: findings go to the agent as notes, never to the person.
            guard agentRun.isPreparing else {
                notes = AgentRunSession.builderNotes(found)
                if notes != nil, agentRun.workRunID == nil { agentRun.pendingBuilderNotes = notes }
                return
            }
            counts = agentRun.applyBuilderCheck(found)
            // Questions join the end of the open questions; the phase never goes back.
            if counts.theirs > 0, agentRun.askedID == nil, !agentRun.waiting, !agentRun.selfFill {
                agentRun.askedID = agentRun.nextQuestion?.id
                agentRun.askedAt = Date()
                asksNow = agentRun.askedID != nil
            }
        }
        guard let updated else { return true }
        if !updated.isPreparing {
            if let notes, updated.workRunID != nil, let taskID = updated.workTaskID {
                let sent = manager.lookups.send(.refine(notes, by: WorkTask.person), to: taskID)
                Self.trace("agent run builder notes sent board=\(boardID.uuidString.prefix(8)) when=landed outcome=\(sent)")
            } else {
                Self.trace("agent run builder check landed after send board=\(boardID.uuidString.prefix(8))"
                           + " notes=\(notes == nil ? "none" : updated.workRunID == nil ? "pending-bind" : "sent")")
            }
            return true
        }
        if updated.builderCheck.status == .failed {
            Self.trace("agent run builder check failed board=\(boardID.uuidString.prefix(8))"
                       + " reason=\(updated.builderCheck.reason) theirs=0 minor=0")
        } else {
            Self.trace("agent run builder check landed board=\(boardID.uuidString.prefix(8))"
                       + " theirs=\(counts.theirs) minor=\(counts.minor) answered=\(counts.answered)"
                       + " phase=\(updated.phase.rawValue) phase_kept=yes asks_now=\(asksNow)")
        }
        renderAgentRunIsland(boardID: boardID)
        if counts.theirs > 0, !updated.waiting {
            voice.announceMilestone(boardID: boardID, context: "Agent run: " + LoopVoice.builderFound(counts.theirs),
                                   needsAnswers: counts.theirs)
        }
        return true
    }

    func dropAgentRunBuilderCheck(boardID: UUID, reason: String) {
        guard let run = AgentRunStore.shared.session(board: boardID), run.builderCheck.isOpen,
              let runID = run.builderCheck.runID else { return }
        AgentRunStore.shared.update(board: boardID, only: run.id) { agentRun in
            agentRun.builderCheck.ended = .failed
            agentRun.builderCheck.reason = "stopped: \(reason)"
        }
        manager.lookups.cancel(runID)
        Self.trace("agent run builder check dropped reason=\(reason) board=\(boardID.uuidString.prefix(8))"
                   + " run=\(runID.uuidString.prefix(8)) phase=\(run.phase.rawValue)")
    }

    // MARK: The project folder

    func chooseLoopProjectFolder(boardID: UUID) {
        Self.trace("loop project folder chooser opened board=\(boardID.uuidString.prefix(8))")
        Task { @MainActor [weak self] in
            // The reply starts before the modal window takes the main thread.
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            let picked = GuideTourV2.runFolderPanel()?.path
            let folder = picked.flatMap { self.manager.setProjectFolder(boardID: boardID, to: $0)?.cwd }
            let brainstorm = BrainstormStore.shared.update(board: boardID) { session in
                guard session.isPreparing, session.question(QuestionLoop.projectFolderID) != nil else { return }
                if folder == nil, session.phase == .draft { session.phase = .frontier }
                session.settleProjectFolder(folder)
            }
            let run = AgentRunStore.shared.update(board: boardID) { run in
                guard run.isPreparing, run.question(QuestionLoop.projectFolderID) != nil else { return }
                if folder == nil, run.phase == .shape || run.phase == .dispatch { run.phase = .sharpen }
                run.settleProjectFolder(folder)
            }
            Self.trace("loop project folder board=\(boardID.uuidString.prefix(8))"
                       + " outcome=\(folder == nil ? (picked == nil ? "cancelled" : "refused") : "set") folder=\(folder ?? "none")")
            if brainstorm != nil { self.renderBrainstorm(boardID: boardID) }
            if run != nil { self.renderAgentRunIsland(boardID: boardID) }
            guard folder != nil else {
                let held = brainstorm?.sendPending == true || run?.sendPending == true
                BrainstormStore.shared.update(board: boardID) { $0.sendPending = false }
                AgentRunStore.shared.update(board: boardID) { $0.sendPending = false }
                if held { Self.trace("loop send dropped board=\(boardID.uuidString.prefix(8)) reason=chooser-cancelled") }
                let id = QuestionLoop.projectFolderID
                let asked = brainstorm.flatMap { $0.isLive ? $0.question(id).map { ("Brainstorm", $0) } : nil }
                    ?? run.flatMap { $0.isLive ? $0.question(id).map { ("Agent run", $0) } : nil }
                if let (pack, question) = asked {
                    self.voice.announceMilestone(boardID: boardID, context: pack + ": no project folder was chosen,"
                        + " so nothing can be checked or built yet. " + LoopVoice.ask(question))
                }
                return
            }
            if brainstorm?.sendPending == true || run?.sendPending == true {
                self.sendPendingLoopBrief(boardID: boardID)
                return
            }
            self.askNewAppIfEmpty(boardID: boardID)
            self.startBrainstormBuilderCheckIfDue(boardID: boardID)
            self.startAgentRunBuilderCheckIfDue(boardID: boardID)
        }
    }

    // MARK: Send and the empty folder

    /// Sent as a turn from the pack's card, like pressing Send, so Jev and the rules see it.
    func sendPendingLoopBrief(boardID: UUID) {
        let brainstorm = BrainstormStore.shared.session(board: boardID).flatMap { $0.isLive && $0.sendPending ? $0 : nil }
        let run = AgentRunStore.shared.session(board: boardID).flatMap { $0.isLive && $0.sendPending ? $0 : nil }
        guard brainstorm != nil || run != nil else { return }
        let ready = brainstorm?.planReady ?? run?.planReady ?? false
        guard ready else { return }
        // What the work cannot start without is asked, one question, before anything goes.
        if let first = brainstorm?.askFirst ?? run?.askFirst {
            Self.trace("loop send waits board=\(boardID.uuidString.prefix(8)) reason=asks-first question=\(first.id)")
            voice.announceMilestone(boardID: boardID, context: LoopVoice.asksFirst(first))
            if first.id == QuestionLoop.projectFolderID { chooseLoopProjectFolder(boardID: boardID) }
            return
        }
        let origin = brainstorm?.islandID ?? run?.islandID
        Self.trace("loop send pending sent board=\(boardID.uuidString.prefix(8))"
                   + " pack=\(brainstorm != nil ? "brainstorm" : "agent-run")")
        Task { [weak self] in
            guard let self else { return }
            let session = self.manager.boards.first { $0.id == boardID }.flatMap { self.manager.session(for: $0) }
            if await self.voice.sendClick(LoopClick.sendWords, originIslandID: origin, session: session) { return }
            Self.trace("loop send pending not put: no conversation or typed-turn lane board=\(boardID.uuidString.prefix(8))")
        }
    }

    /// A held send goes once the person answers the question it waited on. The folder chooser sends on its own.
    func sendOnceStartIsSettled<P: LoopPack>(before: P?, after: P?, boardID: UUID) {
        guard let waited = before?.askFirst, waited.id != QuestionLoop.projectFolderID,
              let after, after.sendPending, after.askFirst == nil else { return }
        sendPendingLoopBrief(boardID: boardID)
    }

    /// Asked once per loop before the builder check; the check waits while it is open.
    func askNewAppIfEmpty(boardID: UUID) {
        guard !manager.hasNoProject(boardID: boardID),
              let folder = manager.boards.first(where: { $0.id == boardID })?.cwd else { return }
        let brainstorm = BrainstormStore.shared.session(board: boardID).flatMap { $0.isPreparing && $0.planReady ? $0 : nil }
        let run = AgentRunStore.shared.session(board: boardID).flatMap { $0.isPreparing && $0.planReady ? $0 : nil }
        guard brainstorm != nil || run != nil,
              brainstorm?.question(QuestionLoop.newAppID) == nil,
              run?.question(QuestionLoop.newAppID) == nil else { return }
        guard QuestionLoop.folderIsEmpty(folder) else { return }
        let question = QuestionLoop.newAppQuestion(folder: folder)
        var asked = false
        if let brainstorm {
            BrainstormStore.shared.update(board: boardID, only: brainstorm.id) { session in
                session.questions.append(question)
                if session.askedID == nil, !session.waiting, !session.selfFill {
                    session.askedID = question.id
                    session.askedAt = Date()
                    asked = true
                }
            }
            renderBrainstorm(boardID: boardID)
        } else if let run {
            AgentRunStore.shared.update(board: boardID, only: run.id) { agentRun in
                agentRun.questions.append(question)
                if agentRun.askedID == nil, !agentRun.waiting, !agentRun.selfFill {
                    agentRun.askedID = question.id
                    agentRun.askedAt = Date()
                    asked = true
                }
            }
            renderAgentRunIsland(boardID: boardID)
        }
        Self.trace("loop empty folder board=\(boardID.uuidString.prefix(8)) folder=\(folder)"
                   + " pack=\(brainstorm != nil ? "brainstorm" : "agent-run") asked_now=\(asked)")
        if asked {
            voice.announceMilestone(boardID: boardID, context: (brainstorm != nil ? "Brainstorm: " : "Agent run: ")
                                    + LoopVoice.ask(question))
        }
    }
}
