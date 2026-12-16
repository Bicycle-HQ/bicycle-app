import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What to send, not how; `URLRequest` needs FoundationNetworking, which WASI lacks.
public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var url: URL
    /// Case-insensitive through the accessors, as `URLRequest`'s.
    public var headers: [String: String]
    public var body: Data?
    /// Seconds. 60 is `URLRequest`'s default.
    public var timeoutInterval: TimeInterval

    public init(url: URL, method: String = "GET", headers: [String: String] = [:],
                body: Data? = nil, timeoutInterval: TimeInterval = 60) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeoutInterval = timeoutInterval
    }

    /// Case-insensitive.
    public func value(forHTTPHeaderField field: String) -> String? {
        if let exact = headers[field] { return exact }
        let lowered = field.lowercased()
        return headers.first { $0.key.lowercased() == lowered }?.value
    }

    /// `nil` removes it. Replaces any spelling differing only in case.
    public mutating func setValue(_ value: String?, forHTTPHeaderField field: String) {
        let lowered = field.lowercased()
        let existing = headers.keys.first { $0.lowercased() == lowered }
        if let existing { headers[existing] = nil }
        if let value { headers[existing ?? field] = value }
    }
}

#if canImport(FoundationNetworking) || os(macOS)
extension HTTPRequest {
    /// Other `URLRequest` settings are dropped; use `merged(into:)` to keep them.
    public init(_ urlRequest: URLRequest) {
        self.init(url: urlRequest.url ?? URL(string: "about:blank")!,
                  method: urlRequest.httpMethod ?? "GET",
                  headers: urlRequest.allHTTPHeaderFields ?? [:],
                  body: urlRequest.httpBody,
                  timeoutInterval: urlRequest.timeoutInterval)
    }

    public var urlRequest: URLRequest {
        merged(into: URLRequest(url: url))
    }

    /// Keeps every other setting of `base`.
    public func merged(into base: URLRequest) -> URLRequest {
        var request = base
        request.url = url
        request.httpMethod = method
        request.allHTTPHeaderFields = headers
        request.httpBody = body
        request.timeoutInterval = timeoutInterval
        return request
    }
}
#endif
