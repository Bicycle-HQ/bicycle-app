import Foundation

public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// Case-insensitive.
    public func value(forHTTPHeaderField field: String) -> String? {
        if let exact = headers[field] { return exact }
        let lowered = field.lowercased()
        return headers.first { $0.key.lowercased() == lowered }?.value
    }
}

/// Status and headers known; body still arriving.
public struct HTTPStreamingResponse<Element: Sendable>: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: AsyncThrowingStream<Element, Error>

    public init(status: Int, headers: [String: String] = [:], body: AsyncThrowingStream<Element, Error>) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// Thrown by `lines(_:)`/`bytes(_:)` for a non-2xx status; `body` is the provider's reason.
public struct HTTPStatusError: Error, LocalizedError, Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public var errorDescription: String? {
        "HTTP \(status): \(String(decoding: body.prefix(300), as: UTF8.self))"
    }
}

/// The one way portable code reaches the network. Only `send` is required.
public protocol HTTPClient: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse

    /// Splits on `\n`, `\r\n` or `\r` and drops blank lines, like `URLSession.AsyncBytes.lines` (SSE readers rely on it).
    /// Any status is returned, not thrown.
    func openLines(_ request: HTTPRequest) async throws -> HTTPStreamingResponse<String>

    func openBytes(_ request: HTTPRequest) async throws -> HTTPStreamingResponse<Data>
}

extension HTTPClient {
    public func openLines(_ request: HTTPRequest) async throws -> HTTPStreamingResponse<String> {
        let response = try await send(request)
        let lines = HTTPLines.split(response.body)
        return HTTPStreamingResponse(status: response.status, headers: response.headers,
                                     body: AsyncThrowingStream { continuation in
                                         for line in lines { continuation.yield(line) }
                                         continuation.finish()
                                     })
    }

    public func openBytes(_ request: HTTPRequest) async throws -> HTTPStreamingResponse<Data> {
        let response = try await send(request)
        return HTTPStreamingResponse(status: response.status, headers: response.headers,
                                     body: AsyncThrowingStream { continuation in
                                         if !response.body.isEmpty { continuation.yield(response.body) }
                                         continuation.finish()
                                     })
    }

    /// SSE/NDJSON lines; a non-2xx status ends the stream with `HTTPStatusError` carrying the whole body.
    public func lines(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let response = try await openLines(request)
                    guard (200..<300).contains(response.status) else {
                        var body = ""
                        for try await line in response.body { body += line + "\n" }
                        throw HTTPStatusError(status: response.status, headers: response.headers,
                                              body: Data(body.utf8))
                    }
                    for try await line in response.body { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A non-2xx status ends the stream with `HTTPStatusError`.
    public func bytes(_ request: HTTPRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let response = try await openBytes(request)
                    guard (200..<300).contains(response.status) else {
                        var body = Data()
                        for try await chunk in response.body { body.append(chunk) }
                        throw HTTPStatusError(status: response.status, headers: response.headers, body: body)
                    }
                    for try await chunk in response.body { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `URLSession.AsyncBytes.lines` rules for clients that receive bodies, not lines.
public enum HTTPLines {
    public static func split(_ body: Data) -> [String] {
        var splitter = Splitter()
        var lines = splitter.feed(body)
        lines += splitter.finish()
        return lines
    }

    /// Feed chunks as they arrive, then `finish()` once.
    public struct Splitter: Sendable {
        private var pending: [UInt8] = []
        private var afterCR = false

        public init() {}

        public mutating func feed(_ chunk: Data) -> [String] {
            var lines: [String] = []
            for byte in chunk {
                if afterCR {
                    afterCR = false
                    if byte == 0x0A { continue }
                }
                switch byte {
                case 0x0A:
                    flush(into: &lines)
                case 0x0D:
                    flush(into: &lines)
                    afterCR = true
                default:
                    pending.append(byte)
                }
            }
            return lines
        }

        public mutating func finish() -> [String] {
            var lines: [String] = []
            flush(into: &lines)
            return lines
        }

        private mutating func flush(into lines: inout [String]) {
            if !pending.isEmpty { lines.append(String(decoding: pending, as: UTF8.self)) }
            pending.removeAll(keepingCapacity: true)
        }
    }
}
