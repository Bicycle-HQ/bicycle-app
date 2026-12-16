import Foundation
import Base

/// The one emitter of `CoreCommand.agentProgress`, fed by `RunEvent`s from whichever runner the host has.
enum AgentProgress {
    /// `nil` for stream events that are not a tool step.
    static func command(_ event: RunEvent, board: UUID, runID: UUID) -> CoreCommand? {
        let progress: (AgentRunState, String?)? = switch event {
        case let .started(run): (run.state == .queued ? .queued : .running, nil)
        case let .agent(_, stream):
            if case let .toolUse(_, name, _) = stream.kind { (.running, name) } else { nil }
        case .answered: (.done, nil)
        case let .failed(_, reason): (.failed, reason)
        case .cancelled: (.cancelled, nil)
        }
        return progress.map { .agentProgress(boardID: board, runID: runID, state: $0.0, step: $0.1) }
    }

    /// For a host's own runs, which carry their board.
    static func command(_ event: RunEvent) -> CoreCommand? {
        let run: WorkRun = switch event {
        case let .started(run), let .agent(run, _), let .answered(run, _), let .failed(run, _), let .cancelled(run): run
        }
        return run.scope.boardID.flatMap { command(event, board: $0, runID: run.id) }
    }

    /// Held by the engine: `RunEvents` holds observers weakly.
    @MainActor
    final class Observer: RunEventObserver {
        let emit: @MainActor (CoreCommand) -> Void
        init(emit: @escaping @MainActor (CoreCommand) -> Void) { self.emit = emit }
        func runEvent(_ event: RunEvent) {
            if let command = AgentProgress.command(event) { emit(command) }
        }
    }
}
