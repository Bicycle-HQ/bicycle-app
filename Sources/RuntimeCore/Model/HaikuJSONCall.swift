import Base
import Foundation

// A direct Messages API call to Haiku, not `claude -p`.
public enum HaikuJSONCall {

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noCredential
        case http(Int)
        case transport(String)
        case badReply

        public var description: String {
            switch self {
            case .noCredential: "no_claude_credential"
            case let .http(status): "http_\(status)"
            case let .transport(detail): "transport \(detail)"
            case .badReply: "bad_reply"
            }
        }
    }

    public static func credential() -> VoiceCredential? {
        CredentialSources.claude(in: CredentialSources.standard())
    }

    #if !os(WASI)
    /// Returns the first JSON object in the reply's text. Never retried.
    public static func call(system: String, user: String, maxTokens: Int = 1024,
                            timeout: TimeInterval = 20,
                            model: String = ModelCatalog.ID.claudeHaiku45) async throws -> Data {
        guard let credential = credential() else { throw Failure.noCredential }
        var request = try VoiceRequest.anthropicSkeleton(credential).urlRequest
        request.timeoutInterval = timeout
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": VoiceRequest.plainSystemBlocks(system, identity: credential.kind == .claudeOAuth),
            "messages": [["role": "user", "content": user]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await BicycleAuthorization.data(for: request)
        } catch {
            throw Failure.transport(String(describing: error).prefix(80).description)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.http(status) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = object["content"] as? [[String: Any]] else { throw Failure.badReply }
        let text = content.compactMap { $0["text"] as? String }.joined()
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close,
              let json = String(text[open...close]).data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: json)) is [String: Any] else { throw Failure.badReply }
        return json
    }
    #endif
}
