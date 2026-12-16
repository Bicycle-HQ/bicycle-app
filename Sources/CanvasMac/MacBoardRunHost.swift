import Foundation
import Base

/// The shared engine's runs on the Mac: the board's own dispatch builds the brief and `LookupCoordinator` keeps the runs.
@MainActor
final class MacBoardRunHost: BoardRunHost, RunEventObserver {
    let runEvents: any RunEvents
    nonisolated var confirmationPolicy: DispatchPolicy { VoicePipelineFactory.confirmationPolicy }
    private let stage: @MainActor (UUID, TurnLane, any ConversationHistoryReading) -> (any FrameProcessor)?
    private let summary: @MainActor (UUID) -> String?
    /// The Mac's digest per board, refreshed on every run event, so a turn reads it off the main actor.
    nonisolated private let digests = Digests()

    init(runEvents: any RunEvents, summary: @escaping @MainActor (UUID) -> String?,
         stage: @escaping @MainActor (UUID, TurnLane, any ConversationHistoryReading) -> (any FrameProcessor)?) {
        self.runEvents = runEvents
        self.summary = summary
        self.stage = stage
        runEvents.addObserver(self)
    }

    func dispatchStage(boardID: UUID, lane: TurnLane, history: any ConversationHistoryReading) -> (any FrameProcessor)? {
        digests.set(summary(boardID), for: boardID)
        return stage(boardID, lane, history)
    }

    nonisolated func inFlightSummary(boardID: UUID) -> String? { digests.get(boardID) }

    func runEvent(_ event: RunEvent) {
        let run: WorkRun = switch event {
        case let .started(run), let .agent(run, _), let .answered(run, _), let .failed(run, _), let .cancelled(run): run
        }
        guard let boardID = run.scope.boardID else { return }
        digests.set(summary(boardID), for: boardID)
        guard case .answered = event else { return }
        // The digest drops an answer after its window; read it again then.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(WorkRun.answeredWindow + 1))
            guard let self else { return }
            self.digests.set(self.summary(boardID), for: boardID)
        }
    }

    private final class Digests: @unchecked Sendable {
        private let lock = NSLock()
        private var byBoard: [UUID: String] = [:]
        func get(_ id: UUID) -> String? { lock.lock(); defer { lock.unlock() }; return byBoard[id] }
        func set(_ text: String?, for id: UUID) { lock.lock(); byBoard[id] = text; lock.unlock() }
    }
}
