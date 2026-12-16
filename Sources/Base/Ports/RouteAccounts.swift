import Foundation

/// The accounts and keys a model route can spend. The route plans decide which one a call takes.
public protocol RouteAccounts: Sendable {
    /// OAuth token or Anthropic key, whichever the sources offer first.
    func claude() -> VoiceCredential?
    /// Even when an API key in an earlier source would win `claude()`.
    func claudeSubscription() -> VoiceCredential?
    func openAIKey() -> VoiceCredential?
    func authoringEndpointKey() -> String?
    func chatGPTConnected() async -> Bool
    /// Attached immediately before the request opens. Throws when not connected.
    var chatGPTAuthorize: ModelCall.Authorize { get }
}
