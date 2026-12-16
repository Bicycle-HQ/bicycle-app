import Foundation
import Base
import RuntimeCore

/// A pure copy of the Mac's `CompletionAnnouncer` rule: speak at once with no conversation, else wait for `listening`; teardown drops held lines.
struct AgentAnnouncements {
    enum Route: Equatable { case speakNow, hold, drop }

    private(set) var pending: [String] = []

    static func route(state: ConversationState, live: Bool) -> Route {
        guard live else { return .speakNow }
        switch state {
        case .listening: return .speakNow
        case .off: return .drop
        case .hearing, .thinking, .speaking, .confirming: return .hold
        }
    }

    mutating func submit(_ line: String, state: ConversationState, live: Bool) -> [String] {
        switch Self.route(state: state, live: live) {
        case .drop: return []
        case .speakNow:
            pending.append(line)
            return release()
        case .hold:
            pending.append(line)
            return []
        }
    }

    mutating func stateChanged(to state: ConversationState, live: Bool) -> [String] {
        switch Self.route(state: state, live: live) {
        case .speakNow: return release()
        case .drop:
            pending.removeAll()
            return []
        case .hold: return []
        }
    }

    private mutating func release() -> [String] {
        let due = pending
        pending.removeAll()
        return due
    }
}

@MainActor
final class WebAgentRuns {
    let runner: any AgentRunner
    /// The runs as the turn's in-flight block reads them, off the main actor.
    nonisolated let inFlight = WebRunsInFlight()
    private(set) var open: [UUID: [UUID]] = [:]
    private var announcements = AgentAnnouncements()
    private var followers: [UUID: Task<Void, Never>] = [:]

    var present: (@MainActor (UUID, String, LookupAnswer) -> Void)?
    var speak: (@MainActor (String) -> Void)?
    var record: (@MainActor (UUID, String) -> Void)?
    var conversation: @MainActor () -> (state: ConversationState, live: Bool) = { (.off, false) }
    var progress: (@MainActor (CoreCommand) -> Void)?

    init(runner: any AgentRunner) {
        self.runner = runner
    }

    func started(_ id: UUID, board: UUID, brief: String) {
        open[board, default: []].append(id)
        inFlight.started(id, board: board, brief: brief)
        Trace.line("agents: run \(id.uuidString.prefix(8)) started board=\(board.uuidString.prefix(8))")
        let runner = runner
        followers[id] = Task.detached { [weak self] in
            do {
                for try await record in runner.events(id, after: nil) {
                    await self?.event(record.event, id: id, board: board, brief: brief)
                }
            } catch is CancellationError {
                self?.inFlight.dropped(id)
                await self?.ended(id, board: board)
            } catch {
                let reason = (error as? WebAgentRunner.Failure)?.spoken ?? "I lost touch with the agent."
                await self?.event(.failed(WebAgentRuns.placeholder(id), reason), id: id, board: board, brief: brief)
            }
        }
    }

    /// False when none is open.
    func cancelLatest(board: UUID) async -> Bool {
        guard let id = open[board]?.last else { return false }
        await runner.cancel(id)
        return true
    }

    func conversationChanged(_ state: ConversationState, live: Bool) {
        for line in announcements.stateChanged(to: state, live: live) { speak?(line) }
    }

    private func event(_ event: RunEvent, id: UUID, board: UUID, brief: String) {
        if let command = AgentProgress.command(event, board: board, runID: id) { progress?(command) }
        switch event {
        case let .answered(_, answer):
            inFlight.answered(id, answer: answer)
            ended(id, board: board)
            Trace.line("agents: run \(id.uuidString.prefix(8)) answered chars=\(answer.detail.count)")
            present?(board, brief, answer)
            announce(answer.spoken, board: board)
        case let .failed(_, reason):
            inFlight.dropped(id)
            ended(id, board: board)
            Trace.line("agents: run \(id.uuidString.prefix(8)) failed: \(reason)")
            announce(reason, board: board)
        case .cancelled:
            inFlight.dropped(id)
            ended(id, board: board)
            Trace.line("agents: run \(id.uuidString.prefix(8)) cancelled")
        case .started, .agent:
            break
        }
    }

    private func announce(_ line: String, board: UUID) {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        record?(board, text)
        let now = conversation()
        for due in announcements.submit(text, state: now.state, live: now.live) { speak?(due) }
    }

    private func ended(_ id: UUID, board: UUID) {
        open[board]?.removeAll { $0 == id }
        if open[board]?.isEmpty == true { open[board] = nil }
        followers[id] = nil
    }

    nonisolated static func placeholder(_ id: UUID) -> WorkRun {
        WorkRun(id: id, brief: "", cwd: "", parentSessionID: nil, verb: .claude,
                scope: .session(id: ""), startedAt: Date(), state: .running)
    }
}

/// The web's agent runs as `InFlightDigest` reads them; lock-backed for off-main reads.
final class WebRunsInFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var runs: [UUID: (board: UUID, run: WorkRun)] = [:]
    private var order: [UUID] = []

    func started(_ id: UUID, board: UUID, brief: String, at now: Date = Date()) {
        let run = WorkRun(id: id, brief: brief, cwd: "", parentSessionID: nil, verb: HarnessRoster.current.defaultID,
                          scope: .board(id: board, sessionID: BicycleEngine.sessionID(for: board)),
                          startedAt: now, state: .running, taskID: id)
        lock.lock(); defer { lock.unlock() }
        if runs[id] == nil { order.append(id) }
        runs[id] = (board, run)
    }

    func answered(_ id: UUID, answer: LookupAnswer, at now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard var entry = runs[id] else { return }
        entry.run.state = .answered(answer)
        entry.run.finishedAt = now
        runs[id] = entry
    }

    func dropped(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        runs[id] = nil
        order.removeAll { $0 == id }
    }

    /// `board`'s block, oldest run first; `nil` when nothing is in flight.
    func summary(board: UUID, now: Date = Date()) -> String? {
        lock.lock()
        // An answer older than the window says nothing any more.
        for id in order {
            guard let entry = runs[id], let finished = entry.run.finishedAt,
                  now.timeIntervalSince(finished) > WorkRun.answeredWindow else { continue }
            runs[id] = nil
        }
        order.removeAll { runs[$0] == nil }
        let lookups = order.compactMap { runs[$0] }.filter { $0.board == board }.map(\.run)
        lock.unlock()
        return InFlightDigest.summary(lookups: lookups, dispatches: [], now: now)
    }
}

/// A confirmed brief starts an agent run; a cancel stops the board's newest open run.
actor WebDispatchSink: FrameProcessor {
    let runs: WebAgentRuns
    let boardID: UUID?

    /// The brief review never opens on the web, so this is the whole receipt.
    static let sentLine = "One moment."

    init(runs: WebAgentRuns, boardID: UUID?) {
        self.runs = runs
        self.boardID = boardID
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        if frame is BackgroundTaskCancellationFrame {
            guard let boardID else { return .consumed }
            let stopped = await runs.cancelLatest(board: boardID)
            await push(OutcomeFrame(outcome: stopped
                ? .dispatched(brief: "", spoken: "Stopped.", announces: .replace)
                : .failed("No agent is running on this board.")))
            return .consumed
        }
        guard let dispatch = frame as? DispatchFrame else { return .pass }
        let brief = dispatch.brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !brief.isEmpty else {
            await push(OutcomeFrame(outcome: .failed("Didn't act on that: there was nothing to send.")))
            return .consumed
        }
        // Nothing is held for a yes on the web.
        if dispatch.taskProposal == .confirm {
            await push(OutcomeFrame(outcome: .continuingExistingResearch(brief: brief)))
            return .consumed
        }
        do {
            let id = try await runs.runner.start(AgentBrief(text: brief, boardID: boardID))
            if let boardID { await runs.started(id, board: boardID, brief: brief) }
        } catch {
            let reason = (error as? WebAgentRunner.Failure)?.spoken ?? "The agent could not be started."
            Trace.line("agents: start failed: \(error)")
            await push(OutcomeFrame(outcome: .failed(reason)))
            return .consumed
        }
        // One who was asked is owed an answer to the yes; otherwise the plan's own line said it.
        await push(OutcomeFrame(outcome: .dispatched(brief: brief, spoken: dispatch.askedFirst ? Self.sentLine : "",
                                                     announces: dispatch.askedFirst ? .replace : .append)))
        return .consumed
    }
}
