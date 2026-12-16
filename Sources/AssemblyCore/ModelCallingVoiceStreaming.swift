import Foundation
import Base

/// Voice transport over one `ModelCalling` call, replayed as the SSE lines of a single delta; lets a host with only `models` answer a turn.
public struct ModelCallingVoiceStreaming: VoiceStreaming {
    public let models: any ModelCalling
    public let wireFormat: VoiceCredential.WireFormat
    public let authorize: ModelCall.Authorize?

    public init(models: any ModelCalling, wireFormat: VoiceCredential.WireFormat,
                authorize: ModelCall.Authorize? = nil) {
        self.models = models
        self.wireFormat = wireFormat
        self.authorize = authorize
    }

    public func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
        let models = models
        let wireFormat = wireFormat
        let authorize = authorize
        return AsyncThrowingStream { continuation in
            let task = Task {
                let result = await models.call(ModelCall(request: request, wireFormat: wireFormat,
                                                         authorize: authorize))
                switch result {
                case let .success(reply):
                    for line in Self.lines(reply, wireFormat: wireFormat) { continuation.yield(line) }
                    continuation.finish()
                case let .failure(failure):
                    continuation.finish(throwing: failure)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public static func lines(_ reply: ModelReply, wireFormat: VoiceCredential.WireFormat) -> [String] {
        let text = jsonString(reply.text)
        switch wireFormat {
        case .openAIChatCompletions:
            let stop = jsonString(reply.stopReason ?? "stop")
            return [
                #"data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"#,
                #"data: {"choices":[{"index":0,"delta":{"content":"# + text + #"},"finish_reason":null}]}"#,
                #"data: {"choices":[{"index":0,"delta":{},"finish_reason":"# + stop + #"}]}"#,
                "data: [DONE]",
            ]
        case .anthropicMessages:
            let stop = jsonString(reply.stopReason ?? "end_turn")
            return [
                "event: message_start",
                #"data: {"type":"message_start","message":{"role":"assistant","content":[]}}"#,
                "event: content_block_start",
                #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
                "event: content_block_delta",
                #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"# + text + #"}}"#,
                "event: content_block_stop",
                #"data: {"type":"content_block_stop","index":0}"#,
                "event: message_delta",
                #"data: {"type":"message_delta","delta":{"stop_reason":"# + stop + #"}}"#,
                "event: message_stop",
                #"data: {"type":"message_stop"}"#,
            ]
        case .openAIResponses, .chatGPTResponses:
            let status = reply.stopReason ?? "completed"
            return [
                "event: response.output_text.delta",
                #"data: {"type":"response.output_text.delta","delta":"# + text + #"}"#,
                "event: response.completed",
                #"data: {"type":"response.completed","response":{"status":"# + jsonString(status) + #"}}"#,
            ]
        }
    }

    /// Quotes included; each raw literal above ends just before the opening quote.
    static func jsonString(_ value: String) -> String {
        let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
