import Foundation

public struct ModelReply: Sendable, Equatable {
    /// Every text delta, concatenated. Reasoning is not included.
    public let text: String
    /// The provider's own stop reason (`end_turn`, `stop`, `completed`, `max_tokens`, ...). `nil` when none.
    public let stopReason: String?
    /// On Anthropic this includes cached input.
    public let inputTokens: Int?
    /// Reasoning included.
    public let outputTokens: Int?

    public init(text: String, stopReason: String?, inputTokens: Int? = nil, outputTokens: Int? = nil) {
        self.text = text
        self.stopReason = stopReason
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public enum ModelCallFailure: Error, Sendable, Equatable {
    /// A content filter declined, or the model refused.
    case refused(provider: String, message: String)
    case http(status: Int, body: String)
    case transport(String)
    case cancelled
}

/// A request built by `VoiceRequest`, its wire format, send-time auth, and an optional character cap.
public struct ModelCall: Sendable {
    /// Attaches auth at send time; throws when the account is not connected, so nothing goes out unauthenticated.
    public typealias Authorize = @Sendable (inout HTTPRequest) async throws -> Void

    public let request: HTTPRequest
    public let wireFormat: VoiceCredential.WireFormat
    public let authorize: Authorize?
    /// Stop reading after this many characters on `.chatGPTResponses` (no output limit).
    public let characterCap: Int?

    public init(request: HTTPRequest, wireFormat: VoiceCredential.WireFormat, authorize: Authorize?,
                characterCap: Int? = nil) {
        self.request = request
        self.wireFormat = wireFormat
        self.authorize = authorize
        self.characterCap = characterCap
    }
}

/// Implemented by Runtime's `HTTPModelClient`.
public protocol ModelCalling: Sendable {
    func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure>
}
