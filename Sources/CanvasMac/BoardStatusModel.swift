import AssemblyCore
import Base
import Foundation
import Observation
import Runtime
import Work

/// The sidebar status replaces the in-app bell and banner. Derived on read from what already tracks runs, so there is no second truth.
@MainActor
@Observable
final class BoardStatusModel {
    struct Attention: Identifiable {
        let id: String
        let boardID: UUID?
        let status: BoardRunStatus
        let title: String
        let detail: String?
        let at: Date
        let notification: SessionNotification?
    }

    static let runningDelay: TimeInterval = 0.3

    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var firstSeen: [String: Date] = [:]
    private var tick = 0

    init(model: AppModel) {
        self.model = model
        seen = Self.loadSeen()
    }

    // MARK: - Finished runs (the Activity pane's source)

    /// Persisted beside `board-run-status.json`. No cutoff: an old failed run shows until its board is opened.
    private var seen: Set<UUID> = []
    static let seenURL = SupportDirectories.supportDirectory.appendingPathComponent("board-run-status-seen.json")

    private static func loadSeen() -> Set<UUID> {
        guard let data = try? Data(contentsOf: seenURL),
              let ids = try? JSONDecoder().decode([UUID].self, from: data) else { return [] }
        return Set(ids)
    }

    private func saveSeen() {
        guard let data = try? JSONEncoder().encode(seen.sorted { $0.uuidString < $1.uuidString }) else { return }
        try? FileManager.default.createDirectory(at: Self.seenURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: Self.seenURL, options: .atomic)
    }

    /// The board's finished runs are seen.
    private func acknowledgeRuns(on boardID: UUID) {
        let ids = model.manager.lookups.runs.filter { $0.scope.boardID == boardID && $0.state.isTerminal }.map(\.id)
        let fresh = Set(ids).subtracting(seen)
        guard !fresh.isEmpty else { return }
        seen.formUnion(fresh)
        saveSeen()
    }

    /// `.cancelled` is the person's own stop and shows nothing.
    private func unseenRuns() -> (failed: [WorkRun], done: [WorkRun]) {
        var failed: [WorkRun] = []
        var done: [WorkRun] = []
        for run in model.manager.lookups.runs where run.scope.boardID != nil && !seen.contains(run.id) {
            switch run.state {
            case .failed: failed.append(run)
            case .answered: done.append(run)
            default: break
            }
        }
        return (failed, done)
    }

    private var store: NotificationStore { model.manager.notifications }
    private var currentID: UUID? { model.manager.selectedSessionID.flatMap(UUID.init(uuidString:)) }

    // MARK: - Running

    private func runningByBoard() -> [UUID: Set<String>] {
        _ = tick
        let boards = model.manager.boards
        var live: [(board: UUID, run: String)] = []
        // A look-up bound to an island turn is that turn's work: keyed by the turn's operation id so it counts once.
        for run in model.manager.lookups.runs where !run.state.isTerminal {
            guard let boardID = run.scope.boardID else { continue }
            let key = TurnLedger.run(run.id).map { "turn-" + $0.op.uuidString } ?? "lookup-" + run.id.uuidString
            live.append((boardID, key))
        }
        for dispatch in model.manager.activityLedger.dispatches where dispatch.finishedAt == nil {
            guard !dispatch.sessionID.isEmpty,
                  let board = boards.first(where: { $0.sessionID == dispatch.sessionID })
                    ?? boards.first(where: { $0.hasSession(dispatch.sessionID) }) else { continue }
            live.append((board.id, "dispatch-" + dispatch.token))
        }
        for (boardID, generation) in TurnLedgerModel.shared.generations {
            switch generation.state {
            case .queued, .started, .firstOutput:
                live.append((boardID, "turn-" + generation.operationID.uuidString))
            default: break
            }
        }
        let runner = model.workflowRunner
        if runner.isRunning, let boardID = runner.boardID, let workflow = runner.workflowID {
            live.append((boardID, "workflow-" + workflow.uuidString))
        }

        let now = Date()
        var seen: [String: Date] = [:]
        var result: [UUID: Set<String>] = [:]
        var pendingDelay = false
        for entry in live {
            let key = "\(entry.board.uuidString)/\(entry.run)"
            let since = firstSeen[key] ?? now
            seen[key] = since
            if now.timeIntervalSince(since) >= Self.runningDelay {
                result[entry.board, default: []].insert(entry.run)
            } else {
                pendingDelay = true
            }
        }
        firstSeen = seen
        if pendingDelay {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(Self.runningDelay * 1000) + 20))
                self?.tick += 1
            }
        }
        return result
    }

    // MARK: - Per board

    func summaries() -> [UUID: BoardRunSummary] {
        if let currentID { acknowledgeRuns(on: currentID) }
        let running = runningByBoard()
        let finished = unseenRuns()
        let runIDs = Set(model.manager.lookups.runs.map(\.id))
        var counts: [UUID: [BoardRunStatus: Int]] = [:]
        for run in finished.failed { counts[run.scope.boardID!, default: [:]][.failed, default: 0] += 1 }
        for run in finished.done where run.scope.boardID != currentID {
            counts[run.scope.boardID!, default: [:]][.doneUnseen, default: 0] += 1
        }
        var questions: [UUID: String] = [:]
        for (boardID, runs) in running { counts[boardID, default: [:]][.running] = runs.count }
        for record in store.items.reversed() where !record.dismissed {
            guard let boardID = record.boardID else { continue }
            if let runID = record.runID, runIDs.contains(runID) { continue }
            switch record.kind {
            case .permission, .question:
                guard Self.isWaiting(record) else { continue }
                counts[boardID, default: [:]][.needsInput, default: 0] += 1
                if questions[boardID] == nil { questions[boardID] = record.detail ?? record.sessionLabel }
            case .error:
                counts[boardID, default: [:]][.failed, default: 0] += 1
            case .completion:
                guard boardID != currentID else { continue }
                counts[boardID, default: [:]][.doneUnseen, default: 0] += 1
            case .notice:
                continue
            }
        }
        let runner = model.workflowRunner
        if let boardID = runner.boardID, let question = runner.question {
            counts[boardID, default: [:]][.needsInput, default: 0] += 1
            if questions[boardID] == nil { questions[boardID] = question.question }
        }
        var out: [UUID: BoardRunSummary] = [:]
        for (boardID, byStatus) in counts {
            guard let top = byStatus.filter({ $0.value > 0 }).max(by: { $0.key.rank < $1.key.rank }) else { continue }
            out[boardID] = BoardRunSummary(status: top.key, count: top.value,
                                           detail: Self.detail(byStatus, question: questions[boardID]))
        }
        return out
    }

    private static func detail(_ byStatus: [BoardRunStatus: Int], question: String?) -> String {
        let order: [BoardRunStatus] = [.needsInput, .failed, .running, .doneUnseen]
        var parts = order.compactMap { status -> String? in
            guard let n = byStatus[status], n > 0 else { return nil }
            return "\(n) \(label(status))"
        }
        .joined(separator: " · ")
        if let question, !question.isEmpty { parts += "\n" + question }
        return parts
    }

    static func label(_ status: BoardRunStatus) -> String {
        switch status {
        case .idle: "idle"
        case .running: "running"
        case .needsInput: "needs input"
        case .failed: "failed"
        case .doneUnseen: "done"
        }
    }

    // MARK: - Needs attention

    /// A builder's question carries no buttons; a permission without them is answered.
    private static func isWaiting(_ record: SessionNotification) -> Bool {
        record.kind == .question || (record.kind == .permission && !record.actions.isEmpty)
    }

    /// A failed board shows red in its own row, not here.
    func attention() -> [Attention] {
        let boards = model.manager.boards
        func name(_ id: UUID?) -> String? { id.flatMap { id in boards.first { $0.id == id }?.name } }
        var questions: [Attention] = []
        for record in store.items.reversed() where !record.dismissed {
            guard Self.isWaiting(record) else { continue }
            questions.append(Attention(id: record.id.uuidString, boardID: record.boardID, status: .needsInput,
                                       title: name(record.boardID) ?? record.sessionLabel,
                                       detail: record.detail, at: record.at, notification: record))
        }
        let runner = model.workflowRunner
        if let boardID = runner.boardID, let question = runner.question {
            questions.append(Attention(id: "workflow-" + question.id.description, boardID: boardID,
                                       status: .needsInput, title: name(boardID) ?? "Workflow",
                                       detail: question.question, at: .distantFuture, notification: nil))
        }
        return questions.sorted { $0.at < $1.at }
    }

    // MARK: - Acting

    func open(_ boardID: UUID) {
        model.manager.selectedSessionID = boardID.uuidString
        store.resolve(boardID: boardID)
        acknowledgeRuns(on: boardID)
    }

    func perform(_ action: SessionNotification.Action, on entry: Attention) {
        guard let notification = entry.notification else { return }
        store.perform(action, on: notification.id)
    }

    func acknowledge(_ entry: Attention) {
        if let boardID = entry.boardID { return open(boardID) }
        if let notification = entry.notification { store.dismiss(notification.id) }
        for record in store.items where !record.dismissed && record.boardID == nil && record.kind == .error {
            store.dismiss(record.id)
        }
    }
}
