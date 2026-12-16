import Foundation
import Synchronization

/// Only the winning completion reaches the caller, even if a provider ignores cancellation.
public enum SourceAnswerDelivery {
    public static func run(timeout: Duration = .seconds(14),
                           write: @escaping @Sendable () async -> SourceAnswerText?) async -> SourceAnswerText? {
        let pending = Pending()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending.start(continuation, timeout: timeout, write: write)
            }
        } onCancel: {
            pending.finish(nil)
        }
    }

    private final class Pending: Sendable {
        private struct State {
            var finished = false
            var continuation: CheckedContinuation<SourceAnswerText?, Never>?
            var writer: Task<Void, Never>?
            var deadline: Task<Void, Never>?
        }
        private let state = Mutex(State())

        func start(_ continuation: CheckedContinuation<SourceAnswerText?, Never>, timeout: Duration,
                   write: @escaping @Sendable () async -> SourceAnswerText?) {
            let alreadyFinished = state.withLock { state in
                guard !state.finished else { return true }
                state.continuation = continuation
                state.writer = Task { self.finish(await write()) }
                state.deadline = Task {
                    do { try await sleepWithoutStalling(for: timeout) }
                    catch { return }
                    self.finish(nil)
                }
                return false
            }
            if alreadyFinished { continuation.resume(returning: nil) }
        }

        func finish(_ answer: SourceAnswerText?) {
            let claimed = state.withLock { state -> State? in
                guard !state.finished else { return nil }
                let claimed = state
                state = State(finished: true)
                return claimed
            }
            guard let claimed else { return }
            claimed.writer?.cancel()
            claimed.deadline?.cancel()
            claimed.continuation?.resume(returning: answer)
        }
    }
}
