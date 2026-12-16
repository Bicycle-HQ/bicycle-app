import Base
import Foundation
import Observation

/// A request done in several iterations, on one task and one agent session so the agent keeps what it made.
/// Only the last iteration's answer is announced; queued feedback after the last runs one extra iteration.
@MainActor
@Observable
package final class IterationLoop: RunEventObserver {
    private struct Loop {
        let total: Int
        /// From 1; past `total` for an extra iteration.
        var current: Int
        var extra: Bool
        /// So Retry sends it again.
        var message: String
        var answered = false
    }

    package struct Failure: Identifiable, Equatable {
        package let taskID: UUID
        package let iteration: Int
        package let total: Int
        package let extra: Bool
        package let reason: String
        /// Feedback waiting when the iteration failed; Retry and Skip send it.
        package let feedback: [String]
        package var id: UUID { taskID }

        package var title: String {
            "\(extra ? "Iteration \(iteration) (extra)" : "Iteration \(iteration) of \(total)") failed: \(reason)"
        }

        package var prompt: StepFailurePrompt {
            let skipsToEnd = extra || iteration >= total
            return StepFailurePrompt(
                id: taskID, source: .iteration, title: title,
                skipNote: skipsToEnd ? "Skip ends the iterations here." : "Skip goes on to the next iteration.",
                trace: "iteration failure shown: task=\(taskID.uuidString.lowercased()) k=\(iteration)/\(total) extra=\(extra)")
        }
    }

    @ObservationIgnored private let manager: SessionManager
    @ObservationIgnored private var loops: [UUID: Loop] = [:]
    /// Oldest first.
    package var failure: Failure? { failed.first }
    /// One per task, in failure order.
    private var failed: [Failure] = []
    /// `spoken` false: say the last answered iteration's held line now. Nil: cancel or removed board.
    @ObservationIgnored package var onEnd: ((_ taskID: UUID, _ spoken: Bool?) -> Void)?

    package init(manager: SessionManager) {
        self.manager = manager
        manager.iterationLoop = self
    }

    // MARK: - Messages

    package nonisolated static func firstMessage(total: Int) -> String {
        "Do this in \(total) iterations. Iteration 1 of \(total): create it." + previewNote(iteration: 1)
    }

    /// An extra iteration's feedback is added by `send`.
    package nonisolated static func message(iteration: Int, total: Int, extra: Bool) -> String {
        if extra {
            return "Iteration \(iteration) (extra): apply the person's feedback below, review, finish,"
                + " and say what changed." + previewNote(iteration: iteration)
        }
        if iteration <= 1 { return firstMessage(total: total) }
        if iteration < total {
            return "Iteration \(iteration) of \(total): review what you made in iteration \(iteration - 1),"
                + " say what to change, then continue." + previewNote(iteration: iteration)
        }
        return "Iteration \(total) of \(total), the last: review, finish, and say what changed across all iterations."
            + previewNote(iteration: iteration)
    }

    /// Previews are keyed by folder, so each iteration writes its own to stay visible.
    package nonisolated static func previewNote(iteration: Int) -> String {
        " If this iteration builds something visual (a page, a mockup, a deck), save it in its own folder"
            + " named for this iteration, such as design/mockups/<name>-iteration-\(iteration)/, leave earlier"
            + " iterations' folders unchanged, and send a recipe for it so it gets its own preview."
    }

    /// The first message, then the composed brief or the person's brief.
    package nonisolated static func firstIterationBrief(_ composed: String?, brief: String, total: Int) -> String {
        firstMessage(total: total) + "\n\n" + (composed ?? brief)
    }

    // MARK: - The loop

    package func begin(taskID: UUID, total: Int) {
        guard total > 1, loops[taskID] == nil else { return }
        loops[taskID] = Loop(total: total, current: 1, extra: false, message: Self.firstMessage(total: total))
        trace(taskID, "begin", loops[taskID]!)
    }

    /// Read before this loop hears the answer (`IslandOutcomeHandler` observes runs first).
    package func isMidLoop(after run: WorkRun) -> Bool {
        guard let loop = loops[run.taskID] else { return false }
        return loop.current < loop.total || !manager.lookups.waitingRequests(of: run.taskID).isEmpty
    }

    package func runEvent(_ event: RunEvent) {
        switch event {
        case let .answered(run, _):
            guard var loop = loops[run.taskID], run.purpose == .person else { return }
            loop.answered = true
            loops[run.taskID] = loop
            let feedback = manager.lookups.waitingRequests(of: run.taskID)
            if loop.current < loop.total {
                send(taskID: run.taskID, iteration: loop.current + 1, extra: false)
            } else if !feedback.isEmpty {
                send(taskID: run.taskID, iteration: loop.current + 1, extra: true)
            } else {
                trace(run.taskID, "done", loop)
                end(run.taskID, spoken: true)
            }
        case let .failed(run, reason):
            guard let loop = loops[run.taskID], run.purpose == .person else { return }
            // The coordinator dropped the waiting feedback with the failure; read it while `.failed` is published.
            failed.removeAll { $0.taskID == run.taskID }
            failed.append(Failure(taskID: run.taskID, iteration: loop.current, total: loop.total,
                                  extra: loop.extra, reason: reason,
                                  feedback: manager.lookups.requestsDroppedByFailure))
            trace(run.taskID, "failed", loop)
        case let .cancelled(run):
            // A reroute cancels one run but leaves the task open; only the person's cancel ends the loop.
            guard let loop = loops[run.taskID], run.purpose == .person,
                  manager.lookups.tasks.first(where: { $0.id == run.taskID })?.isOpen != true else { return }
            trace(run.taskID, "cancelled", loop)
            end(run.taskID, spoken: nil)
        case .started, .agent:
            break
        }
    }

    /// The board was deleted or cleared (`SessionManager.stopLiveWork`).
    package func endLoops(onBoard boardID: UUID) {
        let onBoard = Set(manager.lookups.tasks.filter { $0.scope.boardID == boardID }.map(\.id))
        for taskID in loops.keys where onBoard.contains(taskID) {
            Trace.line("iteration loop task=\(taskID.uuidString.lowercased()) ended: board stopped")
            end(taskID, spoken: nil)
        }
    }

    /// Iteration 1 starts fresh, because its session may never have existed.
    package func retry() {
        guard let failed = takeFailure(), let loop = loops[failed.taskID] else { return }
        let first = !failed.extra && failed.iteration <= 1
        let message = Self.withFeedback(loop.message, failed.feedback)
        guard let run = manager.lookups.continueTask(failed.taskID, with: message, fresh: first) else {
            trace(failed.taskID, "retry not started", loop)
            end(failed.taskID, spoken: false)
            return
        }
        // Kept because resuming cleared the waiting feedback; a second failure must resend this message.
        if var kept = loops[failed.taskID] {
            kept.message = message
            loops[failed.taskID] = kept
        }
        trace(failed.taskID, "sent=retry fresh=\(first) run=\(run.id.uuidString.lowercased())", loop)
    }

    package func skip() {
        guard let failed = takeFailure(), let loop = loops[failed.taskID] else { return }
        guard !failed.extra, failed.iteration < loop.total else {
            trace(failed.taskID, "skipped the last", loop)
            end(failed.taskID, spoken: false)
            return
        }
        send(taskID: failed.taskID, iteration: failed.iteration + 1, extra: false, carrying: failed.feedback)
    }

    package func stop() {
        guard let failed = takeFailure(), let loop = loops[failed.taskID] else { return }
        trace(failed.taskID, "stopped", loop)
        end(failed.taskID, spoken: false)
    }

    private func send(taskID: UUID, iteration: Int, extra: Bool, carrying: [String] = []) {
        guard var loop = loops[taskID] else { return }
        let feedback = carrying + manager.lookups.waitingRequests(of: taskID)
        let message = Self.withFeedback(Self.message(iteration: iteration, total: loop.total, extra: extra),
                                        feedback)
        guard let run = manager.lookups.continueTask(taskID, with: message) else {
            trace(taskID, "not started k=\(iteration)", loop)
            end(taskID, spoken: false)
            return
        }
        loop.current = iteration
        loop.extra = extra
        loop.message = message
        loops[taskID] = loop
        trace(taskID, "sent=refine run=\(run.id.uuidString.lowercased()) feedback=\(feedback.count)", loop)
    }

    /// A retry of a retry adds lines under the existing header.
    private static func withFeedback(_ message: String, _ feedback: [String]) -> String {
        guard !feedback.isEmpty else { return message }
        let lines = feedback.joined(separator: "\n")
        return message.contains(feedbackHeader) ? message + "\n" + lines : message + "\n\n" + feedbackHeader + lines
    }

    private static let feedbackHeader = "The person's feedback: "

    private func takeFailure() -> Failure? {
        failed.isEmpty ? nil : failed.removeFirst()
    }

    /// A loop with no answered iteration has no line to say.
    private func end(_ taskID: UUID, spoken: Bool?) {
        let answered = loops.removeValue(forKey: taskID)?.answered == true
        failed.removeAll { $0.taskID == taskID }
        onEnd?(taskID, answered ? spoken : nil)
    }

    private func trace(_ taskID: UUID, _ what: String, _ loop: Loop) {
        Trace.line("iteration loop task=\(taskID.uuidString.lowercased()) k=\(loop.current)/\(loop.total)"
                   + " extra=\(loop.extra) \(what)")
    }
}
