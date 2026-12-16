import Foundation

/// The transport seam: returns the body as raw SSE lines while it streams. `VoiceStream.events` turns them into deltas.
public protocol VoiceStreaming: Sendable {
    func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error>
    /// `spoken` lets a transport have the server speak the reply itself; others ignore it.
    /// A requirement so calls through `any VoiceStreaming` reach the conformer.
    func stream(_ request: HTTPRequest, spoken: SpokenReplyContext?) -> AsyncThrowingStream<String, Error>
}

extension VoiceStreaming {
    public func stream(_ request: HTTPRequest, spoken: SpokenReplyContext?)
        -> AsyncThrowingStream<String, Error> {
        stream(request)
    }
}

/// The spoken-text filter settings a server needs to speak the reply itself.
public struct SpokenReplyContext: Sendable, Equatable {
    public var filters: Data

    public init(filters: Data) {
        self.filters = filters
    }

    public init(config: any SpokenFilterConfigEncoding) {
        self.filters = config.wireJSON()
    }
}

public protocol SpokenFilterConfigEncoding: Sendable {
    /// Sent as `filters` in `reply.generate`.
    func wireJSON() -> Data
}

extension SpokenFilterConfigEncoding where Self: Encodable {
    public func wireJSON() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)) ?? Data("{}".utf8)
    }
}

extension SpokenFilterConfig: SpokenFilterConfigEncoding {}
