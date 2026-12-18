import Base
import KnowledgeBase
import Compose
import Stage
import Work
import SwiftUI

// Everything dispatched is shown in activity. The working island is the live view; this is the record.

struct ActivityLedgerView: View {
    @Environment(AppModel.self) private var model
    let sessionID: String
    let boardID: UUID
    /// `nil` renders no Cancel: a brief injected over the socket belongs to a session Canvas did not spawn.
    var onCancel: ((String) -> Void)?

    private var entries: [ActivityEntry] {
        model.manager.activityLedger.entries(
            inSession: sessionID,
            lookups: model.manager.lookups.runs(inScopeOf: sessionID)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            contextRow
            if entries.isEmpty {
                emptyState
            } else {
                Text("Activity").font(Typography.title)
                let groups = taskGroups
                if groups.tasks.isEmpty {
                    ForEach(entries) { entry in
                        row(entry)
                    }
                } else {
                    // Each task, its label and status, then its runs; runs of no task at the bottom.
                    ForEach(groups.tasks.filter { $0.task.state == .open }, id: \.task.id) { group in
                        taskHeader(group.task)
                        ForEach(group.entries) { entry in
                            row(entry)
                                .padding(.leading, Space.lg)
                        }
                    }
                    let closed = groups.tasks.filter { $0.task.state == .closed }
                    if !closed.isEmpty {
                        Text("Closed")
                            .font(Typography.label)
                            .foregroundStyle(.secondary)
                            .padding(.top, Space.xs)
                        ForEach(closed, id: \.task.id) { group in
                            Text(group.task.label)
                                .font(Typography.body)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            ForEach(group.entries) { entry in
                                row(entry)
                                    .padding(.leading, Space.lg)
                            }
                        }
                    }
                    if !groups.rest.isEmpty {
                        Text("Not in a task")
                            .font(Typography.label)
                            .foregroundStyle(.secondary)
                            .padding(.top, Space.xs)
                        ForEach(groups.rest) { entry in
                            row(entry)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(sessionID)
    }

    private var taskGroups: (tasks: [(task: BoardTask, entries: [ActivityEntry])], rest: [ActivityEntry]) {
        let store = model.manager.boardTasks
        let all = store.tasks(boardID: boardID)
        guard !all.isEmpty else { return ([], entries) }
        let workTasks = model.manager.lookups.tasks
        var order: [UUID] = []
        var grouped: [UUID: [ActivityEntry]] = [:]
        var rest: [ActivityEntry] = []
        for entry in entries {
            guard case let .lookup(run) = entry else { rest.append(entry); continue }
            let linked = workTasks.first { $0.id == run.taskID }?.boardTaskID
                ?? all.first { $0.runIDs.contains(run.id) }?.id
            guard let taskID = linked, all.contains(where: { $0.id == taskID }) else {
                rest.append(entry)
                continue
            }
            if grouped[taskID] == nil { order.append(taskID) }
            grouped[taskID, default: []].append(entry)
        }
        let idle = all.filter { $0.state == .open && grouped[$0.id] == nil }
            .sorted { $0.updatedAt > $1.updatedAt }.map(\.id)
        let tasks = (order + idle).compactMap { id in
            all.first { $0.id == id }.map { (task: $0, entries: grouped[id] ?? []) }
        }
        return (tasks, rest)
    }

    private func taskHeader(_ task: BoardTask) -> some View {
        let status = model.canvasRegistry.coordinator(for: boardID)?.canvas.taskAreas
            .first { $0.id == task.id }?.status
            ?? Self.status(TaskAreaWiring.runState(of: task, model: model))
        return HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Circle()
                .fill(NavigatorView.statusColor(status))
                .frame(width: 8, height: 8)
            Text(task.label)
                .font(Typography.body)
                .fontWeight(.semibold)
                .textSelection(.enabled)
            Text(status.rawValue)
                .font(Typography.label)
                .foregroundStyle(.secondary)
        }
        .padding(.top, Space.xs)
    }

    private static func status(_ state: TaskRunState) -> BoardTask.AreaStatus {
        state.needsYou ? .needsYou : state.running ? .running : BoardTask.AreaStatus(ended: state.ended)
    }

    @ViewBuilder
    private func row(_ entry: ActivityEntry) -> some View {
        switch entry {
        case let .lookup(run):
            LookupLedgerRow(run: run, boardID: boardID)
        case let .dispatch(record):
            DispatchLedgerRow(record: record, monitor: model.manager.dispatchActivity,
                              onCancel: onCancel)
        case let .notice(notice):
            Label(notice.text, systemImage: "bell")
                .font(Typography.body)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var contextRow: some View {
        switch model.manager.contextState(for: boardID) {
        case .ready:
            // A quiet line; a small spinner while the project is still read.
            if let line = model.manager.kbLine(for: boardID) ?? model.manager.boardIndexLine(for: boardID) {
                HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                    if model.manager.isReadingRepo(for: boardID) {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(line)
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                    if model.manager.isReadingRepo(for: boardID) {
                        Button("Stop") { model.manager.stopReadingRepo(for: boardID) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }
        case .loading:
            HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(BoardContextState.loadingTitle)
                        .font(Typography.body)
                    Text(model.manager.boardMemoryLine(for: boardID)
                         ?? model.manager.boardIndexLine(for: boardID)
                         ?? "Bicycle is reading this project so the voice agent can answer from it.")
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    let reading = model.manager.isReadingRepo(for: boardID)
                    let canTalkNow = !model.manager.keywordIndexPending(for: boardID)
                    if reading || canTalkNow {
                        HStack(spacing: Space.sm) {
                            if reading {
                                Button("Stop") { model.manager.stopReadingRepo(for: boardID) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                            if canTalkNow {
                                Button("Talk now") { model.manager.skipTalkWait(for: boardID) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
        }
    }

    /// An idle ledger says it is idle, so the box does not read as broken.
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Label("Nothing dispatched yet", systemImage: "tray")
                .font(Typography.body)
                .foregroundStyle(.secondary)
            Text("Background tasks and briefs from this board are listed here, newest first.")
                .font(Typography.label)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - A look-up

/// No answer body or activity feed: the run's working island shows those.
private struct LookupLedgerRow: View {
    @Environment(AppModel.self) private var model
    let run: WorkRun
    let boardID: UUID

    private var title: String { model.manager.taskLabel(forRun: run) ?? run.result.name }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                // The meta line goes under the title: beside the buttons it wrapped a word per line.
                HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                    Image(systemName: icon)
                        .foregroundStyle(iconStyle)
                    Text(title)
                        .font(Typography.body)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: Space.md) {
                        if !run.state.isTerminal {
                            Button("Cancel") { model.manager.lookups.cancel(run.id, byUser: true) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        Button("Brief") { model.revealBrief(for: run, boardID: boardID) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        // A change run in the board's worktree shows its own range.
                        if model.hasChangeRange(runID: run.id, boardID: boardID) {
                            Button("Diff") { model.openRunDiff(runID: run.id, boardID: boardID) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        // A run from another board is listed, but its island is not this board's to show.
                        if run.scope.boardID == boardID {
                            Button("Show") { model.showRun(run) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                    .fixedSize()
                }
                HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                    Image(systemName: icon)
                        .hidden()
                    meta
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if case let .failed(reason) = run.state {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(Typography.label)
                    .foregroundStyle(Palette.warning)
            }
        }
        .padding(Space.lg)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: Space.md))
    }

    /// A harness that cannot fork the parent session (Codex) never shows `cold`.
    private var startedCold: Bool {
        run.parentSessionID == nil
            && HarnessRegistry.current.adapter(for: run.verb)?.capabilities.forksParentSession == true
    }

    private var verbLabel: String {
        HarnessRegistry.current.displayName(for: run.verb)
    }

    private var icon: String {
        switch run.state {
        case .queued: "clock"
        case .running: "magnifyingglass"
        case .answered: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .cancelled: "xmark.circle"
        }
    }

    private var iconStyle: some ShapeStyle {
        switch run.state {
        case .answered: AnyShapeStyle(Palette.success)
        case .failed: AnyShapeStyle(Palette.warning)
        case .queued, .running, .cancelled: AnyShapeStyle(.secondary)
        }
    }

    /// One `Text`, so it truncates at its tail rather than wrapping each part.
    @ViewBuilder
    private var meta: some View {
        if case .running = run.state {
            TimelineView(.periodic(from: run.startedAt, by: 1)) { context in
                Text(metaText(now: context.date))
            }
        } else {
            Text(metaText(now: run.finishedAt ?? run.startedAt))
        }
    }

    /// Model and reasoning are sealed onto the run at launch; reading Settings here would misreport old rows.
    private func metaText(now: Date) -> String {
        let reasoning: String
        if run.reasoningEffort != .modelDefault {
            reasoning = "\(run.reasoningEffort.displayName) reasoning"
        } else if let effort = run.effectiveEffort {
            reasoning = "\(ReasoningEffort(rawValue: effort)?.displayName ?? effort.capitalized) reasoning"
        } else {
            reasoning = "Default reasoning"
        }
        let model = run.model ?? run.effectiveModel ?? "Default model"
        var parts = [verbLabel, model, reasoning, statusText(now: now)]
        if startedCold { parts.append("cold") }
        return parts.joined(separator: " · ")
    }

    private func statusText(now: Date) -> String {
        switch run.state {
        case .queued:
            return "Queued"
        case .running:
            return "Running · \(ActivityElapsed.text(from: run.startedAt, to: now))"
        case let .answered(answer):
            let took = ActivityElapsed.text(from: run.startedAt, to: run.finishedAt ?? run.startedAt)
            if let cost = answer.costUSD {
                return "Answered in \(took) · $\(String(format: "%.2f", cost))"
            }
            return "Answered in \(took)"
        case .failed:
            let took = ActivityElapsed.text(from: run.startedAt, to: run.finishedAt ?? run.startedAt)
            return run.stoppedAtLimit ? "Timed out after \(took)" : "Failed after \(took)"
        case .cancelled:
            return "Cancelled"
        }
    }
}

// MARK: - A dispatched brief

/// Keeps the feed disclosure: a dispatched brief has no island, so this row is its only surface.
/// The feed lives only while the run runs plus five minutes, so the disclosure is conditional.
private struct DispatchLedgerRow: View {
    let record: ActivityLedger.DispatchRun
    let monitor: DispatchActivityMonitor
    let onCancel: ((String) -> Void)?

    @State private var expansion: LookupActivity.FeedExpansion

    init(record: ActivityLedger.DispatchRun, monitor: DispatchActivityMonitor,
         onCancel: ((String) -> Void)?) {
        self.record = record
        self.monitor = monitor
        self.onCancel = onCancel
        _expansion = State(initialValue: LookupActivity.FeedExpansion(live: record.finishedAt == nil))
    }

    private var isRunning: Bool { record.finishedAt == nil }
    private var activity: [String] { monitor.activity(for: record.token) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            // The permission question renders on the board (`BoardPermissionOverlay`), not here.
            HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                Image(systemName: isRunning ? "paperplane" : "checkmark.circle")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(record.brief)
                        .font(Typography.body)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    status
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isRunning {
                    if let onCancel {
                        Button("Cancel") { onCancel(record.token) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    ProgressView().controlSize(.small)
                }
            }

            if isRunning, !expansion.isOpen {
                ActivityLines(lines: activity)
            }

            if !activity.isEmpty {
                ActivityDisclosure(title: isRunning ? "What it's doing" : "What it did",
                                   isLive: isRunning, expansion: $expansion) {
                    ActivityLines(lines: activity, limit: nil, truncates: false)
                }
            }
        }
        .padding(Space.lg)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: Space.md))
    }

    @ViewBuilder
    private var status: some View {
        if let finishedAt = record.finishedAt {
            Text("Finished after \(ActivityElapsed.text(from: record.dispatchedAt, to: finishedAt))")
        } else {
            TimelineView(.periodic(from: record.dispatchedAt, by: 1)) { context in
                Text("Working · \(ActivityElapsed.text(from: record.dispatchedAt, to: context.date))")
            }
        }
    }
}

// MARK: - Shared

enum ActivityElapsed {
    static func text(from start: Date, to end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
    }
}
