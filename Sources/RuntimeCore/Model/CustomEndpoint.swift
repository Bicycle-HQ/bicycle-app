import Foundation

/// Appends the chat-completions suffix only when missing: hosts print a bare root, `/v1`, or the full path.
public enum CustomEndpoint {

    public static let chatCompletionsPath = "chat/completions"
    public static let versionPath = "v1"

    public enum ResolveError: Error, Equatable {
        case notAnHTTPSURL(String)
    }

    /// `https` only because the URL carries an API key; plain `http` is allowed for a loopback host only.
    public static func chatCompletions(base: String, allowInsecureHTTP: Bool = false) throws -> URL {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let host = components.host, !host.isEmpty,
              components.scheme == "https"
                || (components.scheme == "http" && (allowInsecureHTTP || isLoopback(host)))
        else { throw ResolveError.notAnHTTPSURL(base) }

        let existing = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !components.path.hasSuffix("/" + chatCompletionsPath) {
            // A bare host gets `/v1` too; appending it unconditionally would give `/v1/v1/…` for roots that have it.
            let segments = existing.isEmpty
                ? [versionPath, chatCompletionsPath]
                : [existing, chatCompletionsPath]
            components.path = "/" + segments.joined(separator: "/")
        }

        guard let url = components.url else { throw ResolveError.notAnHTTPSURL(base) }
        return url
    }

    static func isLoopback(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
    }

    /// A local model takes no key, so a lane on such a host sends no Authorization header.
    public static func isLocal(base: String) -> Bool {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URLComponents(string: trimmed)?.host, !host.isEmpty else { return false }
        return isLoopback(host)
    }
}
