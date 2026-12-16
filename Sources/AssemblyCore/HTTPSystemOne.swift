import Foundation
import Synchronization
import Base
import RuntimeCore
import Decide

/// A failed or timed-out call marks the route down for 30 s; a cancelled one marks nothing. On the
/// web the host adds the bearer.
public final class HTTPSystemOne: JevAsking {
    public static let downtime: TimeInterval = 30

    private let http: any HTTPClient
    private let resolve: @Sendable () -> JevEndpoint?
    private let trace: @Sendable (String) -> Void
    private let down = Mutex<(endpoint: JevEndpoint, until: Date)?>(nil)

    public static let bicycleCloud: @Sendable () -> JevEndpoint? = {
        SystemOneRoute.resolve(route: .bicycleCloud, customEndpoint: "", customModel: "", customKey: nil)
    }

    public init(http: any HTTPClient, endpoint: @escaping @Sendable () -> JevEndpoint? = HTTPSystemOne.bicycleCloud,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.http = http
        self.resolve = endpoint
        self.trace = trace
    }

    public static func request(endpoint: JevEndpoint, state: [String: Any], questions: [String: Any],
                               timeout: TimeInterval) throws -> HTTPRequest {
        var request = HTTPRequest(url: endpoint.url, method: "POST")
        if let token = endpoint.token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        request.body = try JSONSerialization.data(withJSONObject: [
            "model": endpoint.model, "state": state, "questions": questions,
        ], options: [.sortedKeys])
        return request
    }

    public var isAvailable: Bool {
        guard let endpoint = resolve() else { return false }
        return !isDown(endpoint)
    }

    private func isDown(_ endpoint: JevEndpoint) -> Bool {
        down.withLock { state in
            guard let state, state.endpoint == endpoint else { return false }
            return Date() < state.until
        }
    }

    public func markUnavailable() {
        guard let endpoint = resolve() else { return }
        mark(endpoint)
    }

    private func mark(_ endpoint: JevEndpoint) {
        down.withLock { $0 = (endpoint, Date().addingTimeInterval(Self.downtime)) }
    }

    public func ask<T: Sendable>(kind: String, operationID: UUID?, state: [String: Any], questions: [String: Any],
                                 timeout: TimeInterval,
                                 decode: @Sendable ([String: Any]) throws -> T) async throws -> T {
        guard let endpoint = resolve() else { throw SystemOneFailure.notConfigured }
        return try await ask(endpoint, kind: kind, state: state, questions: questions, timeout: timeout,
                             decode: decode)
    }

    private func ask<T: Sendable>(_ endpoint: JevEndpoint, kind: String, state: [String: Any],
                                  questions: [String: Any], timeout: TimeInterval,
                                  decode: @Sendable ([String: Any]) throws -> T) async throws -> T {
        let request = try Self.request(endpoint: endpoint, state: state, questions: questions, timeout: timeout)
        let startedAt = Date()
        let requestBytes = request.body?.count ?? 0
        do {
            let response = try await http.send(request)
            guard (200..<300).contains(response.status) else {
                throw SystemOneFailure.badStatus(response.status,
                                                 String(decoding: response.body.prefix(500), as: UTF8.self))
            }
            guard let root = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
                  let answers = root["answers"] as? [String: Any]
            else { throw SystemOneFailure.malformed("missing answers") }
            let value = try decode(answers)
            traceLatency(kind: kind, startedAt: startedAt, requestBytes: requestBytes, outcome: "ok")
            return value
        } catch {
            let outcome = isCancellation(error) ? "cancelled" : "failed error=\(error.localizedDescription.prefix(160))"
            traceLatency(kind: kind, startedAt: startedAt, requestBytes: requestBytes, outcome: outcome)
            throw error
        }
    }

    public func decideAnswer<T: Sendable>(kind: String, operationID: UUID?, state: [String: Any],
                                          questions: [String: Any], timeout: TimeInterval,
                                          decode: @Sendable ([String: Any]) throws -> T,
                                          fallback: @Sendable () async throws -> T) async throws -> (value: T, fromJev: Bool) {
        if let endpoint = resolve(), !isDown(endpoint) {
            do {
                return (try await ask(endpoint, kind: kind, state: state, questions: questions, timeout: timeout,
                                      decode: decode), true)
            } catch {
                // A turn the person cut cancels its call: Jev is not down.
                if isCancellation(error) { throw error }
                mark(endpoint)
                trace("jev \(kind) failed — \(error.localizedDescription); using voice fallback")
            }
        }
        return (try await fallback(), false)
    }

    private func traceLatency(kind: String, startedAt: Date, requestBytes: Int, outcome: String) {
        let elapsed = Int(Date().timeIntervalSince(startedAt) * 1_000)
        trace("jev \(kind) latency=\(elapsed)ms request_bytes=\(requestBytes) outcome=\(outcome) route=http")
    }
}
