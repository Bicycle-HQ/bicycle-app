import Foundation

public typealias WebSocketMessage = BicycleSocketMessage

/// Implemented by `URLSessionWebSocketConnector` on the Mac and the browser's `WebSocket` on the web.
public protocol WebSocketConnection: Sendable {
    func send(text: String) async throws
    func send(binary: Data) async throws
    /// Throws once the socket has failed or closed.
    func receive() async throws -> WebSocketMessage
    /// `normally`: a normal closure (1000); otherwise going away (1001).
    func close(normally: Bool)
}

/// Opening never fails: a refused socket surfaces on the first `receive()`.
public protocol WebSocketConnecting: Sendable {
    /// `protocols` are offered as `Sec-WebSocket-Protocol`.
    func connect(url: URL, protocols: [String]) -> any WebSocketConnection
}
