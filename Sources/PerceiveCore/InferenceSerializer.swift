import Foundation

/// One model operation at a time; a reset drains the one in flight so a suspended CoreML call
/// cannot write stale caches. Work runs in an unstructured `Task` so a barge-in's cancellation
/// never reaches the model call.
public actor InferenceSerializer {
    private var inFlight: (id: UUID, task: Task<Void, Error>)?

    public init() {}

    /// The predecessor is drained with `try?`: an error belongs only to the caller that submitted the work.
    public func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
        await drain()

        let id = UUID()
        let task = Task { try await work() }
        inFlight = (id, task)

        defer { clear(id) }
        try await task.value
    }

    /// Never cancels: a half-finished CoreML decode is the state a reset must not observe.
    public func drain() async {
        guard let previous = inFlight else { return }
        _ = try? await previous.task.value
        clear(previous.id)
    }

    /// A later `run` may already have replaced the slot; blanking it would let two model calls overlap.
    private func clear(_ id: UUID) {
        guard inFlight?.id == id else { return }
        inFlight = nil
    }
}
