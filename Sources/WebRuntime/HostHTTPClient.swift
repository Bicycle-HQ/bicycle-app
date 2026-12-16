import Base
import Foundation
import Synchronization

/// Holds no Cloud key: the host attaches the person's bearer for the Cloud origin.
public struct HostHTTPClient: HTTPClient {
    let bridge: HostBridge

    public init(bridge: HostBridge) {
        self.bridge = bridge
    }

    static func payload(_ request: HTTPRequest) -> JSONValue {
        var fields: [String: JSONValue] = [
            "method": .string(request.method),
            "url": .string(request.url.absoluteString),
            "headers": .object(request.headers.mapValues { .string($0) }),
            "timeout": .number(request.timeoutInterval),
        ]
        if let body = request.body { fields["body"] = .string(body.base64EncodedString()) }
        return .object(fields)
    }

    struct Head: Decodable {
        var status: Int
        var headers: [String: String]?
    }

    struct WholeResponse: Decodable {
        var status: Int
        var headers: [String: String]?
        var body: String?
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        // Waits a little past the host's own timeout so the host's error is the one reported.
        let timeout: Duration? = bridge.defaultTimeout == nil ? nil : .seconds(request.timeoutInterval + 5)
        let reply = try await bridge.call("http.send", Self.payload(request),
                                          timeout: timeout, as: WholeResponse.self)
        guard let body = Data(base64Encoded: reply.body ?? "") else {
            throw HostCallError.badReply(op: "http.send", reason: "body is not base64")
        }
        return HTTPResponse(status: reply.status, headers: reply.headers ?? [:], body: body)
    }

    /// Lines are cut here with `URLSession`'s rules.
    public func openLines(_ request: HTTPRequest) async throws -> HTTPStreamingResponse<String> {
        try await open("http.lines", request) { splitter, chunk in
            splitter.feed(Data(chunk.utf8))
        } finish: { splitter in
            splitter.finish()
        }
    }

    public func openBytes(_ request: HTTPRequest) async throws -> HTTPStreamingResponse<Data> {
        try await open("http.bytes", request) { _, chunk in
            guard let data = Data(base64Encoded: chunk) else {
                throw HostCallError.badReply(op: "http.bytes", reason: "chunk is not base64")
            }
            return data.isEmpty ? [] : [data]
        } finish: { _ in [] }
    }

    /// The first chunk is the response head (`{"status": …, "headers": {…}}`); later chunks are the body.
    private func open<Element: Sendable>(
        _ op: String, _ request: HTTPRequest,
        convert: @escaping @Sendable (inout HTTPLines.Splitter, String) throws -> [Element],
        finish: @escaping @Sendable (inout HTTPLines.Splitter) -> [Element]
    ) async throws -> HTTPStreamingResponse<Element> {
        let (_, chunks) = bridge.stream(op, Self.payload(request))
        let (body, output) = AsyncThrowingStream<Element, Error>.makeStream()
        let head = HeadSlot()

        let reader = Task {
            var splitter = HTTPLines.Splitter()
            var sawHead = false
            do {
                for try await chunk in chunks {
                    if !sawHead {
                        sawHead = true
                        do {
                            let parsed = try JSONDecoder().decode(Head.self, from: Data(chunk.utf8))
                            head.resolve(.success(parsed))
                        } catch {
                            throw HostCallError.badReply(op: op, reason: "first chunk is not a response head")
                        }
                        continue
                    }
                    for element in try convert(&splitter, chunk) { output.yield(element) }
                }
                guard sawHead else { throw HostCallError.badReply(op: op, reason: "the stream ended before its head") }
                for element in finish(&splitter) { output.yield(element) }
                output.finish()
            } catch {
                if !sawHead || !head.isResolved { head.resolve(.failure(Task.isCancelled ? CancellationError() : error)) }
                output.finish(throwing: Task.isCancelled ? CancellationError() : error)
            }
        }
        output.onTermination = { _ in reader.cancel() }

        let parsed = try await withTaskCancellationHandler {
            try await head.value()
        } onCancel: {
            reader.cancel()
        }
        return HTTPStreamingResponse(status: parsed.status, headers: parsed.headers ?? [:], body: body)
    }
}

final class HeadSlot: Sendable {
    private let state = Mutex<(result: Result<HostHTTPClient.Head, Error>?, waiter: CheckedContinuation<HostHTTPClient.Head, Error>?)>((nil, nil))

    var isResolved: Bool { state.withLock { $0.result != nil } }

    func resolve(_ result: Result<HostHTTPClient.Head, Error>) {
        let waiter = state.withLock { s -> CheckedContinuation<HostHTTPClient.Head, Error>? in
            guard s.result == nil else { return nil }
            s.result = result
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume(with: result)
    }

    func value() async throws -> HostHTTPClient.Head {
        try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLock { s -> Result<HostHTTPClient.Head, Error>? in
                if let result = s.result { return result }
                s.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }
}
