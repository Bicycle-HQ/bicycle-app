import Base
import Foundation

/// `ws.open` is a host stream: its ID names the socket, each frame is one chunk, `hostEnd` is the close.
public struct HostWebSocketConnecting: WebSocketConnecting {
    let bridge: HostBridge

    public init(bridge: HostBridge) {
        self.bridge = bridge
    }

    public func connect(url: URL, protocols: [String]) -> any WebSocketConnection {
        let (id, frames) = bridge.stream("ws.open", [
            "url": .string(url.absoluteString),
            "protocols": .array(protocols.map { .string($0) }),
        ])
        return HostWebSocketConnection(bridge: bridge, socketID: id, frames: frames)
    }
}

public enum HostWebSocketError: Error, Sendable, Equatable {
    case closed
    case badFrame(String)
}

public actor HostWebSocketConnection: WebSocketConnection {
    let bridge: HostBridge
    nonisolated let socketID: Int
    private var frames: AsyncThrowingStream<String, Error>.AsyncIterator

    init(bridge: HostBridge, socketID: Int, frames: AsyncThrowingStream<String, Error>) {
        self.bridge = bridge
        self.socketID = socketID
        self.frames = frames.makeAsyncIterator()
    }

    public func send(text: String) async throws {
        _ = try await bridge.call("ws.send", ["socket": .number(Double(socketID)), "text": .string(text)])
    }

    public func send(binary: Data) async throws {
        _ = try await bridge.call("ws.send", ["socket": .number(Double(socketID)),
                                              "binary": .string(binary.base64EncodedString())])
    }

    public func receive() async throws -> WebSocketMessage {
        // An actor cannot await a mutating call on its own property; the iterator copy reads the same shared storage.
        var iterator = frames
        let next = try await iterator.next(isolation: self)
        frames = iterator
        guard let chunk = next else { throw HostWebSocketError.closed }
        let frame = try JSONDecoder().decode([String: String].self, from: Data(chunk.utf8))
        if let text = frame["text"] { return .text(text) }
        if let binary = frame["binary"] {
            guard let data = Data(base64Encoded: binary) else { throw HostWebSocketError.badFrame("binary is not base64") }
            return .binary(data)
        }
        throw HostWebSocketError.badFrame(chunk)
    }

    public nonisolated func close(normally: Bool) {
        let bridge = bridge
        let payload: JSONValue = ["socket": .number(Double(socketID)), "code": normally ? 1000 : 1001]
        Task { _ = try? await bridge.call("ws.close", payload) }
    }
}
