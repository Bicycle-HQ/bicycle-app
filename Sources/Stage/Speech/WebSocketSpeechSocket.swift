import Base
import Foundation
import RuntimeCore

/// Protocol decisions stay in `BicycleCloudSpeechSession`.
public struct WebSocketSpeechSocketOpener: BicycleSpeechSocketOpening {
    public static let subprotocol = "saral.tts.v2"

    private let connector: any WebSocketConnecting
    private let baseURL: @Sendable () -> String

    /// `baseURL` is read on every open, so a Settings change reaches the next mic session.
    public init(connector: any WebSocketConnecting,
                baseURL: @escaping @Sendable () -> String = { FastMode.baseURL }) {
        self.connector = connector
        self.baseURL = baseURL
    }

    public static func endpoint(baseURL: String) -> URL? {
        var url = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if url.hasPrefix("https://") { url = "wss://" + url.dropFirst("https://".count) }
        else if url.hasPrefix("http://") { url = "ws://" + url.dropFirst("http://".count) }
        return URL(string: url + "/v1/audio/speech/ws")
    }

    public func openSocket() -> (any BicycleSpeechSocket)? {
        guard let endpoint = Self.endpoint(baseURL: baseURL()) else { return nil }
        // A server without `saral.tts.v2` refuses the subprotocol, failing the open over to the system voice.
        return WebSocketSpeechSocket(connection: connector.connect(url: endpoint, protocols: [Self.subprotocol]))
    }
}

public struct WebSocketSpeechSocket: BicycleSpeechSocket {
    public let connection: any WebSocketConnection

    public init(connection: any WebSocketConnection) {
        self.connection = connection
    }

    public func send(_ text: String) async throws {
        try await connection.send(text: text)
    }

    public func receive() async throws -> BicycleSocketMessage {
        try await connection.receive()
    }

    public func close(normally: Bool) {
        connection.close(normally: normally)
    }
}
