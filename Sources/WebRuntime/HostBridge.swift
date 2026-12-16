import Base
import Foundation
import Synchronization

public enum HostCallError: Error, Sendable, Equatable, LocalizedError {
    case failed(op: String, message: String)
    /// The bridge has already sent `cancel` for it.
    case timedOut(op: String)
    case badReply(op: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .failed(op, message): return "\(op): \(message)"
        case let .timedOut(op): return "\(op): the host did not answer in time"
        case let .badReply(op, reason): return "\(op): unexpected reply (\(reason))"
        }
    }
}

/// A `Mutex`-guarded class, not an actor, so a continuation is registered and its command sent in one step:
/// a reply can never arrive for an ID the table does not hold yet. Late replies for cancelled IDs are dropped.
public final class HostBridge: Sendable {
    public typealias Send = @Sendable (CoreCommand) -> Void

    private struct Pending {
        var op: String
        var continuation: CheckedContinuation<JSONValue, Error>
        var timeout: Task<Void, Never>?
    }

    private struct State {
        var nextID = 1
        var calls: [Int: Pending] = [:]
        var streams: [Int: (op: String, continuation: AsyncThrowingStream<String, Error>.Continuation)] = [:]
        var cancelledEarly: Set<Int> = []
    }

    private let send: Send
    private let state = Mutex(State())
    /// `nil` waits for ever.
    public let defaultTimeout: Duration?

    /// `send` is called synchronously, with no lock held.
    public init(defaultTimeout: Duration? = .seconds(120), send: @escaping Send) {
        self.defaultTimeout = defaultTimeout
        self.send = send
    }

    // MARK: Calls

    public func call(_ op: String, _ payload: JSONValue = .null, timeout: Duration? = nil) async throws -> JSONValue {
        let id = state.withLock { s -> Int in
            defer { s.nextID += 1 }
            return s.nextID
        }
        let limit = timeout ?? defaultTimeout
        defer { state.withLock { _ = $0.cancelledEarly.remove(id) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
                let registered = state.withLock { s -> Bool in
                    if s.cancelledEarly.remove(id) != nil { return false }
                    s.calls[id] = Pending(op: op, continuation: continuation, timeout: nil)
                    return true
                }
                guard registered else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let limit {
                    let timer = Task { [weak self] in
                        // Sliced on WASI: a pending 120 s timeout must not hold every shorter sleep.
                        do { try await sleepWithoutStalling(for: limit) } catch { return }
                        guard !Task.isCancelled else { return }
                        self?.fail(id, with: HostCallError.timedOut(op: op), cancelHost: true)
                    }
                    let stillPending = state.withLock { s -> Bool in
                        guard s.calls[id] != nil else { return false }
                        s.calls[id]?.timeout = timer
                        return true
                    }
                    if !stillPending { timer.cancel() }
                }
                send(.hostCall(callID: id, op: op, payload: payload))
            }
        } onCancel: {
            let wasPending = state.withLock { s -> Bool in
                if s.calls[id] != nil { return true }
                s.cancelledEarly.insert(id)
                return false
            }
            if wasPending { fail(id, with: CancellationError(), cancelHost: true) }
        }
    }

    public func call<T: Decodable>(_ op: String, _ payload: JSONValue = .null, timeout: Duration? = nil,
                                   as type: T.Type) async throws -> T {
        let reply = try await call(op, payload, timeout: timeout)
        do {
            return try reply.decoded(as: T.self)
        } catch {
            throw HostCallError.badReply(op: op, reason: String(describing: error))
        }
    }

    private func fail(_ id: Int, with error: Error, cancelHost: Bool) {
        let pending = state.withLock { $0.calls.removeValue(forKey: id) }
        guard let pending else { return }
        pending.timeout?.cancel()
        pending.continuation.resume(throwing: error)
        if cancelHost { sendCancel(["callID": .number(Double(id))]) }
    }

    // MARK: Streams

    /// Synchronous so a caller that needs the ID (a WebSocket) has it before the first `await`.
    public func stream(_ op: String, _ payload: JSONValue = .null) -> (id: Int, chunks: AsyncThrowingStream<String, Error>) {
        let (chunks, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let id = state.withLock { s -> Int in
            defer { s.nextID += 1 }
            s.streams[s.nextID] = (op, continuation)
            return s.nextID
        }
        continuation.onTermination = { [weak self] termination in
            guard let self else { return }
            // Still registered means the host never ended it: the reader stopped or was cancelled.
            let open = self.state.withLock { $0.streams.removeValue(forKey: id) } != nil
            if open, case .cancelled = termination {
                self.sendCancel(["streamID": .number(Double(id))])
            }
        }
        send(.hostStream(streamID: id, op: op, payload: payload))
        return (id, chunks)
    }

    private func sendCancel(_ payload: [String: JSONValue]) {
        let id = state.withLock { s -> Int in
            defer { s.nextID += 1 }
            return s.nextID
        }
        send(.hostCall(callID: id, op: "cancel", payload: .object(payload)))
    }

    // MARK: Incoming

    /// An answer for an ID that is not pending is dropped and still returns true.
    @discardableResult
    public func receive(_ event: CoreEvent) -> Bool {
        switch event {
        case let .hostReply(callID, result):
            let pending = state.withLock { $0.calls.removeValue(forKey: callID) }
            guard let pending else { return true }
            pending.timeout?.cancel()
            switch result {
            case let .ok(payload): pending.continuation.resume(returning: payload)
            case let .error(message): pending.continuation.resume(throwing: HostCallError.failed(op: pending.op, message: message))
            }
            return true
        case let .hostChunk(streamID, data):
            let continuation = state.withLock { $0.streams[streamID]?.continuation }
            continuation?.yield(data)
            return true
        case let .hostEnd(streamID, error):
            let entry = state.withLock { $0.streams.removeValue(forKey: streamID) }
            guard let entry else { return true }
            if let error {
                entry.continuation.finish(throwing: HostCallError.failed(op: entry.op, message: error))
            } else {
                entry.continuation.finish()
            }
            return true
        default:
            return false
        }
    }

    public var pendingCount: (calls: Int, streams: Int) {
        state.withLock { ($0.calls.count, $0.streams.count) }
    }

    public var cancelledEarlyCount: Int {
        state.withLock { $0.cancelledEarly.count }
    }
}

// MARK: - JSONValue helpers

extension JSONValue {
    public func decoded<T: Decodable>(as type: T.Type) throws -> T {
        try CoreProtocol.makeDecoder().decode(T.self, from: CoreProtocol.makeEncoder().encode(self))
    }

    public init<T: Encodable>(encoding value: T) throws {
        self = try CoreProtocol.makeDecoder().decode(JSONValue.self, from: CoreProtocol.makeEncoder().encode(value))
    }

    public subscript(key: String) -> JSONValue? {
        if case let .object(fields) = self { return fields[key] }
        return nil
    }

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case let .number(value) = self, let int = Int(exactly: value) { return int }
        return nil
    }
}
