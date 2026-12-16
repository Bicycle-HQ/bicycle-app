import Base
import Compose
import Foundation
import Stage
import Work

// The agent run's live feed: a bound work run's events are filed under helpers (`AgentRunHelpers`); the island is rewritten at most once a second.

/// Held by `AppModel` because run observers are held weakly.
@MainActor
final class AgentRunBoardFeed: RunEventObserver {
    weak var app: AppModel?

    static let renderInterval: TimeInterval = 1
    static let tickInterval: TimeInterval = 5

    static let spokenInterval: TimeInterval = 120

    private var renderArmed: Set<UUID> = []
    /// A loop whose generation is no longer the board's stops.
    private var tickGeneration: [UUID: Int] = [:]
    private var spokenAt: [UUID: Date] = [:]
    private var heldAlerts: [UUID: [AgentRunHelpers.Alert]] = [:]
    private var releaseArmed: Set<UUID> = []
    var backReading: Set<UUID> = []
    var backPending: Set<UUID> = []
    var backTicking: Set<UUID> = []

    @discardableResult
    func forget(board: UUID) -> Int {
        if tickGeneration[board] != nil { tickGeneration[board, default: 0] += 1 }
        renderArmed.remove(board)
        spokenAt[board] = nil
        releaseArmed.remove(board)
        backReading.remove(board)
        backPending.remove(board)
        backTicking.remove(board)
        return heldAlerts.removeValue(forKey: board)?.count ?? 0
    }

    func runEvent(_ event: RunEvent) {
        if adversaryEvent(event) { return }
        if app?.brainstormRunEvent(event) == true { return }
        if app?.agentRunBuilderCheckEvent(event) == true { return }
        switch event {
        case let .started(run): started(run)
        case let .agent(run, event): feed(run, event)
        case let .answered(run, answer): ended(run, failure: nil, stopped: false, report: answer.spoken, detail: answer.detail)
        case let .failed(run, reason): ended(run, failure: reason, stopped: false)
        case let .cancelled(run): ended(run, failure: nil, stopped: true)
        }
    }

    private func boardOf(_ run: WorkRun) -> UUID? {
        guard let board = run.scope.boardID, let session = AgentRunStore.shared.session(board: board),
              session.workTaskID == run.taskID else { return nil }
        return board
    }

    /// Working, read from the run record.
    private func working(_ board: UUID) -> AgentRunSession? {
        guard let session = AgentRunStore.shared.session(board: board), session.phase == .sent,
              !session.isDone(AgentRunStore.shared.work(of: session)) else { return nil }
        return session
    }

    private func started(_ run: WorkRun) {
        guard let board = bind(run) else { return }
        app?.renderAgentRunIsland(boardID: board)
    }

    /// The one decision "is this run the card's work?". Binds the run to the board's sent agent run and returns the
    /// board; nil when the run is not the card's. Asked first by the working-island path, so it is idempotent.
    @discardableResult
    func bind(_ run: WorkRun) -> UUID? {
        guard run.purpose == .person, let board = run.scope.boardID,
              let session = AgentRunStore.shared.session(board: board), session.phase == .sent else { return nil }
        if session.workRunID == run.id { return board }
        // Bound by identity: the send's turn id is the task id of the run it starts.
        guard session.workTaskID == run.taskID else { return nil }
        let now = Date()
        if session.workRunID != nil {
            AgentRunStore.shared.update(board: board, only: session.id) { agentRun in
                agentRun.workRunID = run.id
                agentRun.foundShown = false
                agentRun.helpers?.reopen(at: now)
                agentRun.tellHelper = nil
                agentRun.tellAt = nil
                agentRun.tellHeardAt = nil
            }
            AppModel.trace("agent run board: later run bound run=\(run.id.uuidString.prefix(8))"
                           + " board=\(board.uuidString.prefix(8))")
            startTicking(board)
            return board
        }
        AgentRunStore.shared.update(board: board, only: session.id) { agentRun in
            agentRun.workRunID = run.id
            agentRun.workFolder = run.cwd
            var helpers = AgentRunHelpers(at: now)
            // Only the out-of-scope list and decisions, not the whole brief.
            helpers.briefSaysNoTests = AgentRunHelpers.saysNoTests(
                (agentRun.outOfScope + agentRun.decisions.map(\.what)).joined(separator: "\n"))
            helpers.planPaths = agentRun.shownParts.map(\.path)
            agentRun.helpers = helpers
        }
        spokenAt[board] = nil
        heldAlerts[board] = nil
        app?.bindAgentRunDoc(boardID: board, taskID: run.taskID, runID: run.id)
        // A builder check that landed between send and bind: its notes go to the work now.
        if let notes = AgentRunStore.shared.session(board: board)?.pendingBuilderNotes {
            AgentRunStore.shared.update(board: board, only: session.id) { $0.pendingBuilderNotes = nil }
            let sent = app?.manager.lookups.send(.refine(notes, by: WorkTask.person), to: run.taskID)
            AppModel.trace("agent run builder notes sent board=\(board.uuidString.prefix(8)) when=bound"
                           + " outcome=\(sent.map { "\($0)" } ?? "no app")")
        }
        // Record where the work starts in git so Back counts only what this run did.
        let cwd = run.cwd
        let sessionID = session.id
        Task { @MainActor [weak self] in
            let (start, before) = await Task.detached(priority: .utility) {
                (AppModel.agentRunGitStart(folder: cwd), Self.readDecisionRows(folder: cwd).count)
            }.value
            AgentRunStore.shared.update(board: board, only: sessionID) { agentRun in
                if agentRun.gitStart == nil {
                    agentRun.gitStart = start
                    if agentRun.startHead.isEmpty { agentRun.startHead = start.head }
                }
                agentRun.decisionRowsBefore = before
            }
            AppModel.trace("agent run board: start head=\(start.head.prefix(10)) branch=\(start.branch)"
                           + " dirty_before=\(start.dirty.count) worktrees=\(start.worktrees.count)"
                           + " branches=\(start.branches.count) decision_rows_before=\(before)"
                           + " board=\(board.uuidString.prefix(8))")
            self?.startTicking(board)
        }
        AppModel.trace("agent run board: bound run=\(run.id.uuidString.prefix(8)) task=\(run.taskID.uuidString.prefix(8))"
                       + " board=\(board.uuidString.prefix(8))")
        return board
    }

    private func feed(_ run: WorkRun, _ event: AgentStreamEvent) {
        guard let board = boardOf(run) else { return }
        rebindWorkFolder(run, board: board)
        let before = AgentRunStore.shared.session(board: board)?.helpers?.helpers.count ?? 0
        var alerts: [AgentRunHelpers.Alert] = []
        let updated = AgentRunStore.shared.update(board: board) { alerts = $0.helpers?.ingest(event) ?? [] }
        let after = updated?.helpers?.helpers.count ?? 0
        if after > before, let helper = updated?.helpers?.helpers.last {
            AppModel.trace("agent run board: helper \(helper.number) started id=\(helper.id.prefix(16))"
                           + " task=\(helper.task.prefix(60))")
        }
        announce(alerts, board: board)
        renderSoon(board)
    }

    /// A run that moved into its worktree re-reads the git start there, so Back counts only worktree changes.
    private func rebindWorkFolder(_ run: WorkRun, board: UUID) {
        guard let session = AgentRunStore.shared.session(board: board), session.workRunID == run.id,
              let folder = session.workFolder, folder != run.cwd else { return }
        let cwd = run.cwd
        let sessionID = session.id
        AgentRunStore.shared.update(board: board, only: sessionID) { $0.workFolder = cwd }
        AppModel.trace("agent run board: work folder moved run=\(run.id.uuidString.prefix(8)) from=\(folder) to=\(cwd)")
        Task { @MainActor in
            let start = await Task.detached(priority: .utility) { AppModel.agentRunGitStart(folder: cwd) }.value
            AgentRunStore.shared.update(board: board, only: sessionID) { agentRun in
                agentRun.gitStart = start
                agentRun.startHead = start.head
            }
        }
    }

    /// Speaks only for stuck work or unasked tests, at most once per `spokenInterval`; alerts in between are spoken together.
    private func announce(_ alerts: [AgentRunHelpers.Alert], board: UUID) {
        for alert in alerts {
            AppModel.trace("agent run watcher board=\(board.uuidString.prefix(8)) helper=\(alert.number)"
                           + " watch=\(alert.watch.rawValue) spoken=\(alert.watch.spoken) line=\(alert.line.prefix(80))")
        }
        let spoken = alerts.filter(\.watch.spoken)
        guard !spoken.isEmpty else { return }
        heldAlerts[board, default: []] += spoken
        releaseAlerts(board)
    }

    private func releaseAlerts(_ board: UUID) {
        let now = Date()
        if let last = spokenAt[board], now.timeIntervalSince(last) < Self.spokenInterval {
            guard releaseArmed.insert(board).inserted else { return }
            let wait = Self.spokenInterval - now.timeIntervalSince(last)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard let self else { return }
                self.releaseArmed.remove(board)
                self.releaseAlerts(board)
            }
            return
        }
        let held = heldAlerts.removeValue(forKey: board) ?? []
        guard !held.isEmpty, working(board) != nil else { return }
        spokenAt[board] = now
        func who(_ alert: AgentRunHelpers.Alert) -> String {
            alert.number == 0 ? "The main agent" : "Helper \(alert.number) (\(alert.task))"
        }
        let context: String
        if held.count == 1, let alert = held.first {
            let ask = alert.watch.unasked
                ? "It did work the brief did not ask for. Say so in one short line, and ask whether to tell it to"
                    + " undo that, or to stop the run."
                : "It looks stuck. Say so in one short line, and ask whether to tell it something or to stop the run."
            context = "Agent run: \(who(alert)): \(alert.line) \(ask)"
        } else {
            context = "Agent run: \(held.count) things on the run board need a look: "
                + held.map { "\(who($0)): \($0.line)" }.joined(separator: " ")
                + " Say in one short line that \(held.count) things need a look, name them briefly, and ask whether"
                + " to tell it something or to stop the run."
        }
        AppModel.trace("agent run watcher spoken board=\(board.uuidString.prefix(8)) alerts=\(held.count)")
        app?.voice.announceMilestone(boardID: board, context: context + " Nothing changes unless the person says so.")
    }

    private func ended(_ run: WorkRun, failure: String?, stopped: Bool, report: String = "", detail: String = "") {
        guard let board = boardOf(run) else { return }
        ended(run, board: board, failure: failure, stopped: stopped, report: report, detail: detail)
    }

    /// After a relaunch the card's run is read back: one that ended while Bicycle was closed is ended on the card
    /// now (its restored record has no task id); one already ended has its git read again.
    func resumed(board: UUID) {
        guard let session = AgentRunStore.shared.session(board: board), session.phase == .sent,
              let work = AgentRunStore.shared.work(of: session), work.state.isTerminal else { return }
        guard session.helpers?.helpers.first?.endedAt == nil else {
            refreshBack(board)
            startBackChecks(board)
            return
        }
        switch work.state {
        case let .answered(answer):
            ended(work, board: board, failure: nil, stopped: false, report: answer.spoken, detail: answer.detail)
        case let .failed(reason): ended(work, board: board, failure: reason, stopped: false)
        default: ended(work, board: board, failure: nil, stopped: true)
        }
    }

    private func ended(_ run: WorkRun, board: UUID, failure: String?, stopped: Bool, report: String = "",
                       detail: String = "") {
        guard AgentRunStore.shared.session(board: board)?.workRunID == run.id else { return }
        let cwd = run.cwd
        Task { @MainActor [weak self] in
            let rows = await Task.detached(priority: .utility) { Self.readDecisionRows(folder: cwd) }.value
            self?.ended(run, board: board, rows: rows, failure: failure, stopped: stopped, report: report,
                        detail: detail)
        }
    }

    private func ended(_ run: WorkRun, board: UUID, rows: [AgentRunHelpers.DecisionRow], failure: String?,
                       stopped: Bool, report: String, detail: String = "") {
        var mine = false
        let updated = AgentRunStore.shared.update(board: board) { agentRun in
            // Checked again: a later run may have started during the read.
            guard agentRun.workRunID == run.id else { return }
            mine = true
            let own = Array(rows.dropFirst(agentRun.decisionRowsBefore))
            agentRun.helpers?.applyDecisions(own)
            agentRun.helpers?.finish(failure: failure, stopped: stopped, at: Date())
            agentRun.tellHelper = nil
            agentRun.tellAt = nil
            agentRun.tellHeardAt = nil
            agentRun.runRows = own
            let said = report.trimmingCharacters(in: .whitespacesAndNewlines)
            agentRun.lastReport = said.isEmpty ? (failure ?? (stopped ? "Stopped before it finished." : "")) : said
            agentRun.back?.report = agentRun.lastReport
            agentRun.reportDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            // Committing, merging or pushing was this run's job, so it can be approved again if git still shows it not done.
            agentRun.back?.approved.subtract(["commit", "merge", "push"])
        }
        guard mine else { return }
        refreshBack(board)
        startBackChecks(board)
        if let check = updated?.back?.adversary, check.status == .waiting {
            startAdversary(boardID: board, number: check.current + 1)
        }
        tickGeneration[board, default: 0] += 1
        if let done = updated {
            let verdicts = done.verdicts()
            AppModel.trace("agent run back: verdicts board=\(board.uuidString.prefix(8)) checks=\(verdicts.count)"
                           + " verified=\(verdicts.filter { $0.kind == .verified }.count)"
                           + " not_verified=\(verdicts.filter { $0.kind == .notVerified }.count)"
                           + " inconclusive=\(verdicts.filter { $0.kind == .inconclusive }.count)")
        }
        AppModel.trace("agent run board: run ended board=\(board.uuidString.prefix(8))"
                       + " outcome=\(failure != nil ? "failed" : stopped ? "stopped" : "answered")"
                       + " helpers=\(max(0, (updated?.helpers?.helpers.count ?? 1) - 1))")
        app?.renderAgentRunIsland(boardID: board)
    }

    // MARK: geui#205 the card controls

    /// Stop ends the whole run (the CLI cannot stop one helper). Returns false when it is not a run board press.
    func control(boardID: UUID, islandID: String, action: IslandAction) -> Bool {
        guard action.actionType == "helper", islandID.hasPrefix("agentrun-") else { return false }
        if let params = (try? JSONSerialization.jsonObject(with: Data(action.paramsJSON.utf8))) as? [String: Any],
           let key = params["helper"] as? String, let item = AgentRunIsland.nextID(key: key) {
            approveNext(boardID: boardID, islandID: islandID, item: item)
            return true
        }
        guard let app,
              let params = (try? JSONSerialization.jsonObject(with: Data(action.paramsJSON.utf8))) as? [String: Any],
              let key = params["helper"] as? String, let control = params["control"] as? String,
              let number = AgentRunIsland.helperNumber(key: key),
              let session = AgentRunStore.shared.session(board: boardID), session.islandID == islandID,
              let taskID = session.workTaskID, let helper = session.helpers?.helper(number: number) else {
            AppModel.trace("agent run control ignored island=\(islandID) params=\(action.paramsJSON.prefix(80))")
            return true
        }
        if control == "show" {
            let work = AgentRunStore.shared.work(of: session)
            if let work { app.showRun(work) }
            AppModel.trace("agent run control show board=\(boardID.uuidString.prefix(8)) helper=\(number)"
                           + " run=\(work.map { String($0.id.uuidString.lowercased().prefix(8)) } ?? "none")")
            return true
        }
        // Stop, Tell it and Approve act on running work only.
        guard working(boardID) != nil else {
            AppModel.trace("agent run control ignored control=\(control) reason=not running"
                           + " board=\(boardID.uuidString.prefix(8))")
            return true
        }
        let name = helper.isMain ? "the main agent" : "helper \(number) (\(helper.task))"
        switch control {
        case "stop":
            let outcome = app.manager.lookups.send(.cancel(by: WorkTask.person), to: taskID)
            AppModel.trace("agent run control stop board=\(boardID.uuidString.prefix(8)) outcome=\(outcome)")
        case "tell":
            AgentRunStore.shared.update(board: boardID, only: session.id) { agentRun in
                agentRun.tellHelper = number
                agentRun.tellAt = Date()
            }
            app.voice.announceMilestone(boardID: boardID, context: "Agent run: the person pressed Tell it on \(name)."
                                        + " Ask them in one short line what to tell it.")
        case "approve":
            // A permission wait is answered via the task's pending consent; anything else goes to the work as a message.
            let pending = helper.watch == .blocked
                ? app.consents.consents.last { consent in
                    guard consent.state == .open, consent.task == taskID,
                          case .permission = consent.source else { return false }
                    return true
                } : nil
            let outcome: String
            if let pending, app.consents.answer(pending.id, granted: true, via: .island) {
                outcome = "consent \(pending.id) allowed"
            } else {
                let who = helper.isMain ? "the main agent" : "helper \(number) (\(helper.task))"
                let what = helper.flag.isEmpty ? "" : " (\(helper.flag))"
                let message = "The person approves what \(who) was waiting for\(what). Go ahead."
                let sent = app.manager.lookups.send(.refine(message, by: WorkTask.person), to: taskID)
                outcome = "\(sent)"
            }
            AgentRunStore.shared.update(board: boardID, only: session.id) { $0.helpers?.approved(number: number) }
            AppModel.trace("agent run control approve board=\(boardID.uuidString.prefix(8)) helper=\(number)"
                           + " outcome=\(outcome)")
            app.renderAgentRunIsland(boardID: boardID)
        default:
            break
        }
        AppModel.trace("agent run control \(control) board=\(boardID.uuidString.prefix(8)) helper=\(number)")
        return true
    }

    // MARK: Writing the island

    private func renderSoon(_ board: UUID) {
        guard renderArmed.insert(board).inserted else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.renderInterval))
            guard let self else { return }
            self.renderArmed.remove(board)
            self.app?.renderAgentRunIsland(boardID: board, journal: false)
        }
    }

    /// Each start is a new generation; the previous loop stops.
    private func startTicking(_ board: UUID) {
        let generation = (tickGeneration[board] ?? 0) + 1
        tickGeneration[board] = generation
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(Self.tickInterval))
                guard let self, self.tickGeneration[board] == generation else { return }
                guard let app = self.app, app.manager.boards.contains(where: { $0.id == board }),
                      let session = self.working(board), let folder = session.workFolder else {
                    if self.tickGeneration[board] == generation { self.tickGeneration[board] = nil }
                    return
                }
                let rows = await Task.detached { Self.readDecisionRows(folder: folder) }.value
                guard self.tickGeneration[board] == generation else { return }
                var alerts: [AgentRunHelpers.Alert] = []
                AgentRunStore.shared.update(board: board, only: session.id) { agentRun in
                    agentRun.helpers?.applyDecisions(Array(rows.dropFirst(agentRun.decisionRowsBefore)))
                    alerts = agentRun.helpers?.tick(now: Date()) ?? []
                }
                self.announce(alerts, board: board)
                self.renderSoon(board)
            }
        }
    }

    nonisolated static func readDecisionRows(folder: String) -> [AgentRunHelpers.DecisionRow] {
        let path = (folder as NSString).appendingPathComponent(".bicycle/decisions.md")
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return AgentRunHelpers.decisionRows(markdown: text)
    }
}
