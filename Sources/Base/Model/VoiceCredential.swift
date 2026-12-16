import Foundation

/// A credential for the voice loop's model calls; the transport follows from it, so no caller branches on provider.
public struct VoiceCredential: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {

    public enum Kind: String, Sendable, Equatable {
        case claudeOAuth
        case anthropicAPIKey
        case openAIAPIKey
        /// Header attached just before send by the app target; CanvasCore never stores the refresh token.
        case chatGPTSubscription
        /// A key for a person-configured endpoint; the only kind with no implied host (see `baseURL`).
        case customAPIKey
        /// No client-side key; Bicycle owns upstream auth, model choice and fallback.
        case bicycleFastMode = "saralFastMode"
        /// Canvas spawns the CLI; auth is CLI login or `CURSOR_API_KEY`, not a request bearer.
        case cursorCLI
    }

    public enum WireFormat: String, Sendable, Equatable {
        case anthropicMessages
        case openAIResponses
        case chatGPTResponses
        /// `POST {base}/v1/chat/completions`, what most "OpenAI-compatible" hosts mean. Not a flag on `openAIResponses`:
        /// body, streaming events and tool schema all differ.
        case openAIChatCompletions
    }

    public let kind: Kind
    public let token: String

    /// Only for `customAPIKey`; hosted routes take their host from `wireFormat`. Stored as typed, so traces show the person's string.
    public let baseURL: String?

    /// Reasoning effort for wire formats that take it as a top-level field; `.endpointDefault` on hosted routes.
    public let effort: EndpointReasoningEffort

    /// Never log the returned value: it holds the token.
    public init(kind: Kind, token: String, baseURL: String? = nil,
                effort: EndpointReasoningEffort = .endpointDefault) {
        self.kind = kind
        self.token = token
        self.baseURL = baseURL
        self.effort = effort
    }

    /// For callers whose effort is fixed regardless of route, e.g. the L1 update check.
    public func asking(effort: EndpointReasoningEffort) -> VoiceCredential {
        VoiceCredential(kind: kind, token: token, baseURL: baseURL, effort: effort)
    }

    /// Whether the endpoint takes Inception's low-latency fields; decided by URL, never by model name. Custom keys only.
    public var isInception: Bool {
        customEndpointHostMatches("inceptionlabs.ai")
    }

    /// Cerebras names the output limit `max_tokens`, not `max_completion_tokens`.
    public var isCerebras: Bool {
        customEndpointHostMatches("cerebras.ai")
    }

    /// Matches a complete URL host only; settings stay one generic custom-endpoint form.
    private func customEndpointHostMatches(_ domain: String) -> Bool {
        guard kind == .customAPIKey,
              let host = baseURL.flatMap({ URLComponents(string: $0)?.host?.lowercased() })
        else { return false }
        return host == domain || host.hasSuffix(".\(domain)")
    }

    public var wireFormat: WireFormat {
        switch kind {
        case .claudeOAuth, .anthropicAPIKey: return .anthropicMessages
        case .openAIAPIKey: return .openAIResponses
        case .chatGPTSubscription: return .chatGPTResponses
        case .customAPIKey, .bicycleFastMode, .cursorCLI: return .openAIChatCompletions
        }
    }

    /// Never renders `token`: these values reach logs. Shows the kind and, where there is one, the host.
    public var description: String {
        guard let host = baseURL.flatMap({ URLComponents(string: $0)?.host }) else {
            return "VoiceCredential(\(kind.rawValue))"
        }
        return "VoiceCredential(\(kind.rawValue) @ \(host))"
    }
    public var debugDescription: String { description }
}
