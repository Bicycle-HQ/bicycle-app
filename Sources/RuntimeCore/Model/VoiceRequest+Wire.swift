import Base
import Foundation

/// The transport follows from the credential's `wireFormat`, so a new provider is a new credential kind.
public enum VoiceRequest {

    public enum BuildError: Error, Equatable {
        case malformedEndpoint(String)
        case unencodableBody(String)
        case unsupportedFormat(String)
    }

    // MARK: - Endpoints

    private static let anthropicEndpoint = "https://api.anthropic.com/v1/messages"
    private static let openAIEndpoint = "https://api.openai.com/v1/responses"
    private static let chatGPTEndpoint = "https://chatgpt.com/backend-api/wham/responses"

    /// The connection warm-up uses this too, so the host it warms is the host a turn reaches.
    public static func endpointURL(for credential: VoiceCredential) throws -> URL {
        switch credential.wireFormat {
        case .anthropicMessages: return try fixedEndpoint(anthropicEndpoint)
        case .openAIResponses: return try fixedEndpoint(openAIEndpoint)
        case .chatGPTResponses: return try fixedEndpoint(chatGPTEndpoint)
        case .openAIChatCompletions:
            guard let base = credential.baseURL else { throw BuildError.malformedEndpoint("") }
            do {
                // A local Bicycle gateway has no client key, so `http://127.0.0.1` is safe; other endpoints need https.
                return try CustomEndpoint.chatCompletions(
                    base: base,
                    allowInsecureHTTP: credential.kind == .bicycleFastMode || credential.kind == .cursorCLI
                )
            } catch {
                throw BuildError.malformedEndpoint(base)
            }
        }
    }

    private static func fixedEndpoint(_ endpoint: String) throws -> URL {
        guard let url = URL(string: endpoint) else { throw BuildError.malformedEndpoint(endpoint) }
        return url
    }

    // MARK: - Anthropic Messages

    public static func anthropicSkeleton(_ credential: VoiceCredential) throws -> HTTPRequest {
        let url = try endpointURL(for: credential)

        var request = HTTPRequest(url: url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        // Exactly one auth header: both produce a failure that reads like a bad token.
        switch credential.kind {
        case .claudeOAuth:
            request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
            request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        case .anthropicAPIKey:
            request.setValue(credential.token, forHTTPHeaderField: "x-api-key")
        case .openAIAPIKey:
            break // unreachable: wireFormat routed us here
        case .chatGPTSubscription:
            break // unreachable: wireFormat routed us here
        case .customAPIKey:
            break // unreachable: wireFormat routed us here
        case .bicycleFastMode, .cursorCLI:
            break // unreachable: wireFormat routed us here
        }
        return request
    }

    // MARK: - OpenAI Responses

    /// A credential with no base URL fails here as malformed rather than going to OpenAI.
    public static func chatCompletionsSkeleton(_ credential: VoiceCredential) throws -> HTTPRequest {
        let url = try endpointURL(for: credential)

        var request = HTTPRequest(url: url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        // An empty token (local model) sends no header rather than `Bearer `.
        if credential.kind == .customAPIKey, !credential.token.isEmpty {
            request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    public static func openAISkeleton(_ credential: VoiceCredential) throws -> HTTPRequest {
        let url = try endpointURL(for: credential)

        var request = HTTPRequest(url: url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Authentication is attached by `ChatGPTAuthorizedSender` just before the request leaves.
    public static func chatGPTSkeleton() throws -> HTTPRequest {
        let url = try fixedEndpoint(chatGPTEndpoint)

        var request = HTTPRequest(url: url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        return request
    }

    public static func encode(_ body: [String: Any]) throws -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        } catch {
            throw BuildError.unencodableBody(error.localizedDescription)
        }
    }

    /// Wire-wide fields only, so no builder forgets one (the classifier once lacked `store: false`).
    public static func baseBody(_ wireFormat: VoiceCredential.WireFormat, model: String) -> [String: Any] {
        var body: [String: Any] = ["model": model]
        switch wireFormat {
        case .openAIResponses, .chatGPTResponses:
            // Both Responses wires are stateless.
            body["store"] = false
        case .anthropicMessages, .openAIChatCompletions:
            break
        }
        return body
    }

    /// Kept in the request builder so authoring, memory, classifier and spoken turns cannot drift.
    public static func chatCompletionLimit(
        _ credential: VoiceCredential, standard: Int, cerebras: Int
    ) -> [String: Any] {
        credential.isCerebras ? ["max_tokens": cerebras] : ["max_completion_tokens": standard]
    }

    /// Without this leading block, every tier above Haiku answers a misleading 429 on OAuth. OAuth path only.
    public static let claudeCodeIdentity = "You are Claude Code, Anthropic's official CLI for Claude."

    /// Cached because the prompt is the same ~15 kB every turn. The identity block is not the breakpoint.
    public static func plainSystemBlocks(_ system: String, identity: Bool) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        if identity {
            blocks.append(["type": "text", "text": claudeCodeIdentity])
        }
        blocks.append([
            "type": "text",
            "text": system,
            "cache_control": ["type": "ephemeral"],
        ])
        return blocks
    }
}
