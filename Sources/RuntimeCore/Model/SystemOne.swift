import Base
import Foundation

/// The System One request contract. The route is chosen by `resolve` in CanvasCore.
public enum SystemOneRoute {}

#if !os(WASI)
extension SystemOneRoute {
    public static func request(endpoint: JevEndpoint, state: [String: Any], questions: [String: Any],
                               timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        if let token = endpoint.token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        var body: [String: Any] = ["model": endpoint.model, "state": state, "questions": questions]
        if let id = PromptSource.serverID(for: PromptSource.questionsText(questions), url: endpoint.url) {
            body["prompt_id"] = id.rawValue
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }
}
#endif

#if !os(WASI)
public typealias SystemOneTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
#endif

public enum SystemOneFailure: LocalizedError, Equatable {
    case notConfigured
    case unavailable
    case badStatus(Int, String)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "System One is not configured"
        case .unavailable: return "System One is marked unavailable"
        case let .badStatus(status, body): return "System One returned HTTP \(status): \(body)"
        case let .malformed(detail): return "Malformed System One response: \(detail)"
        }
    }
}

#if !os(WASI)
// A failed System One falls back to the voice model and its route is down for 30 s.
public final class SystemOneClient: @unchecked Sendable {
    public enum Source: String, Sendable { case jev, fallback }

    public static let downtime: TimeInterval = 30

    private let resolve: @Sendable () -> JevEndpoint?
    private let transport: SystemOneTransport
    private let trace: @Sendable (String) -> Void
    private let callLog: @Sendable () -> (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var down: (endpoint: JevEndpoint, until: Date)?

    public static let urlSession: SystemOneTransport = { try await BicycleAuthorization.data(for: $0) }

    public init(endpoint: @escaping @Sendable () -> JevEndpoint?,
                transport: @escaping SystemOneTransport = SystemOneClient.urlSession,
                trace: @escaping @Sendable (String) -> Void = { _ in },
                callLog: @escaping @Sendable () -> (@Sendable (String) -> Void)? = { nil }) {
        self.resolve = endpoint
        self.transport = transport
        self.trace = trace
        self.callLog = callLog
    }

    public var endpoint: JevEndpoint? { resolve() }

    public var isAvailable: Bool {
        guard let endpoint = resolve() else { return false }
        return !isDown(endpoint)
    }

    private func isDown(_ endpoint: JevEndpoint) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let down, down.endpoint == endpoint else { return false }
        return Date() < down.until
    }

    public func markUnavailable() {
        guard let endpoint = resolve() else { return }
        mark(endpoint)
    }

    private func mark(_ endpoint: JevEndpoint) {
        lock.lock(); down = (endpoint, Date().addingTimeInterval(Self.downtime)); lock.unlock()
    }

    /// Throws on any failure and leaves availability alone; the caller decides what a failure means.
    public func ask<T: Sendable>(kind: String, operationID: UUID? = nil, state: [String: Any],
                                 questions: [String: Any], timeout: TimeInterval,
                                 decode: @Sendable ([String: Any]) throws -> T) async throws -> T {
        guard let endpoint = resolve() else { throw SystemOneFailure.notConfigured }
        return try await ask(endpoint, kind: kind, operationID: operationID, state: state,
                             questions: questions, timeout: timeout, decode: decode)
    }

    private func ask<T: Sendable>(_ endpoint: JevEndpoint, kind: String, operationID: UUID?,
                                  state: [String: Any], questions: [String: Any], timeout: TimeInterval,
                                  decode: @Sendable ([String: Any]) throws -> T) async throws -> T {
        // Read once, so a call that started logging finishes logging.
        let log = callLog()
        let request = try SystemOneRoute.request(endpoint: endpoint, state: state, questions: questions,
                                                 timeout: timeout)
        let startedAt = Date()
        let requestBytes = request.httpBody?.count ?? 0
        let traceID = TurnLedger.$scope.withValue(operationID.map { TurnLedger.Scope(op: $0, part: "jev_\(kind)") }) {
            ModelTrace.request(component: "jev.\(kind)", request: request)
        }
        var answered = false
        let spanKey = "turn.jev.\(kind)"
        let spanContext = operationID.map { TurnTracing.context($0, key: spanKey) }
        var spanAttributes: [String: ProductEventValue] = [
            "canvas.jev.kind": .string(kind),
            "canvas.jev.route": .string(BicycleAuthorization.isBicycle(endpoint.url) ? "saral" : "own_endpoint"),
        ]
        func endSpan(error: String?) {
            TurnTracing.record(operationID, "turn.jev", key: spanKey, start: startedAt,
                             attributes: spanAttributes, error: error)
        }
        do {
            let (data, response) = try await TurnTracing.$active.withValue(spanContext) {
                try await transport(request)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            ModelTrace.response(traceID, status: status, body: data)
            guard (200..<300).contains(status) else {
                throw SystemOneFailure.badStatus(status, String(decoding: data.prefix(500), as: UTF8.self))
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = root["answers"] as? [String: Any]
            else { throw SystemOneFailure.malformed("missing answers") }
            answered = true
            spanAttributes.merge(Self.spanAttributes(root: root, answers: answers)) { _, new in new }
            log?(JevCallLog.line(kind: kind, operationID: operationID?.uuidString, state: state,
                                 questions: questions, answers: answers))
            let value = try decode(answers)
            traceLatency(kind: kind, startedAt: startedAt, requestBytes: requestBytes, outcome: "ok")
            ModelTrace.event(traceID, stage: "decision", data: answers)
            ModelTrace.finish(traceID)
            spanAttributes["canvas.jev.outcome"] = .string("ok")
            endSpan(error: nil)
            return value
        } catch {
            if !answered {
                log?(JevCallLog.line(kind: kind, operationID: operationID?.uuidString, state: state,
                                     questions: questions, answers: nil, failure: error.localizedDescription))
            }
            ModelTrace.finish(traceID, error: error.localizedDescription)
            // A call the next partial superseded must not read as `outcome=failed`.
            let cancelled = Self.isCancellation(error)
            traceLatency(kind: kind, startedAt: startedAt, requestBytes: requestBytes,
                         outcome: cancelled ? "cancelled" : "failed error=\(error.localizedDescription.prefix(160))")
            spanAttributes["canvas.jev.outcome"] = .string(cancelled ? "cancelled" : "failed")
            endSpan(error: cancelled ? nil : String(error.localizedDescription.prefix(300)))
            throw error
        }
    }

    /// On any failure, including a rejected decode, the route is down for 30 s and `fallback` answers. A cancel is rethrown.
    public func decide<T: Sendable>(kind: String, operationID: UUID? = nil, state: [String: Any],
                                    questions: [String: Any], timeout: TimeInterval,
                                    decode: @Sendable ([String: Any]) throws -> T,
                                    fallback: @Sendable () async throws -> T) async throws -> (value: T, source: Source) {
        if let endpoint = resolve(), !isDown(endpoint) {
            do {
                return (try await ask(endpoint, kind: kind, operationID: operationID, state: state,
                                      questions: questions, timeout: timeout, decode: decode), .jev)
            } catch {
                // A cancel is not a failure: Jev stays up and nothing falls back.
                if Self.isCancellation(error) { throw error }
                mark(endpoint)
                TurnTracing.record(operationID, "turn.jev.fallback", key: "turn.jev.fallback.\(kind)", start: Date(),
                                 attributes: ["canvas.jev.kind": .string(kind),
                                              "canvas.jev.source": .string("voice_fallback")])
                trace("jev \(kind) failed — \(error.localizedDescription); using voice fallback")
            }
        }
        return (try await fallback(), .fallback)
    }

    static func spanAttributes(root: [String: Any], answers: [String: Any]) -> [String: ProductEventValue] {
        var attributes: [String: ProductEventValue] = [:]
        for key in ["step", "source", "served_by", "model"] {
            if let value = root[key] as? String { attributes["canvas.jev.\(key)"] = .string(value) }
        }
        for (name, raw) in answers {
            if let number = raw as? Double {
                attributes["canvas.jev.answer.\(name)"] = .double(number)
            } else if let flag = raw as? Bool {
                attributes["canvas.jev.answer.\(name)"] = .bool(flag)
            } else if let object = raw as? [String: Any] {
                if let value = object["value"] as? String ?? object["choice"] as? String {
                    attributes["canvas.jev.answer.\(name)"] = .string(value)
                }
                if let score = object["score"] as? Double { attributes["canvas.jev.answer.\(name)"] = .double(score) }
                if let confidence = object["confidence"] as? Double {
                    attributes["canvas.jev.answer.\(name).confidence"] = .double(confidence)
                }
            }
        }
        return attributes
    }

    public static func isCancellation(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func traceLatency(kind: String, startedAt: Date, requestBytes: Int, outcome: String) {
        let elapsedMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1_000)
        trace("jev \(kind) latency=\(elapsedMilliseconds)ms request_bytes=\(requestBytes) outcome=\(outcome)")
    }
}
#endif
