#if !os(WASI)
import Base
import Foundation
import RuntimeCore

/// Attaches the Bicycle bearer and retries once after a token refresh on a 401.
public struct URLSessionHTTPClient: HTTPClient {
    public let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let (data, response) = try await BicycleAuthorization.data(for: request.urlRequest, session: session)
        let http = response as? HTTPURLResponse
        return HTTPResponse(status: http?.statusCode ?? 0, headers: Self.headers(of: http), body: data)
    }

    public func openLines(_ request: HTTPRequest) async throws -> HTTPStreamingResponse<String> {
        let (bytes, response) = try await BicycleAuthorization.bytes(for: request.urlRequest, session: session)
        let http = response as? HTTPURLResponse
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPStreamingResponse(status: http?.statusCode ?? 0, headers: Self.headers(of: http), body: lines)
    }

    /// `URLSession.AsyncBytes` yields one byte at a time, so bytes are gathered into chunks.
    public func openBytes(_ request: HTTPRequest) async throws -> HTTPStreamingResponse<Data> {
        let (bytes, response) = try await BicycleAuthorization.bytes(for: request.urlRequest, session: session)
        let http = response as? HTTPURLResponse
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    var chunk = Data()
                    chunk.reserveCapacity(Self.chunkSize)
                    for try await byte in bytes {
                        chunk.append(byte)
                        if chunk.count >= Self.chunkSize {
                            continuation.yield(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPStreamingResponse(status: http?.statusCode ?? 0, headers: Self.headers(of: http), body: chunks)
    }

    static let chunkSize = 16 * 1024

    static func headers(of response: HTTPURLResponse?) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in response?.allHeaderFields ?? [:] {
            if let key = key as? String { headers[key] = "\(value)" }
        }
        return headers
    }
}

/// A refused handshake refreshes the token and reopens once.
public struct URLSessionWebSocketConnector: WebSocketConnecting {
    public let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connect(url: URL, protocols: [String]) -> any WebSocketConnection {
        URLSessionWebSocketConnection(
            task: BicycleWebSocketConnection(url: url, protocols: protocols, session: session))
    }
}

struct URLSessionWebSocketConnection: WebSocketConnection {
    struct UnsupportedMessage: Error {}

    let task: BicycleWebSocketConnection

    func send(text: String) async throws {
        try await task.send(.string(text))
    }

    func send(binary: Data) async throws {
        try await task.send(.data(binary))
    }

    func receive() async throws -> WebSocketMessage {
        switch try await task.receive() {
        case let .string(text): return .text(text)
        case let .data(data): return .binary(data)
        @unknown default: throw UnsupportedMessage()
        }
    }

    func close(normally: Bool) {
        task.cancel(with: normally ? .normalClosure : .goingAway)
    }
}
#endif
