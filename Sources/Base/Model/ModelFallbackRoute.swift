import Foundation

/// The direct-API authoring route matching the board's agent, tried when the configured one refuses.
public struct ModelFallbackRoute: Sendable {
    /// For the trace line only.
    public let route: String
    public let credential: VoiceCredential
    public let model: String
    public let authorize: ModelCall.Authorize?

    public init(route: String, credential: VoiceCredential, model: String,
                authorize: ModelCall.Authorize?) {
        self.route = route
        self.credential = credential
        self.model = model
        self.authorize = authorize
    }
}
