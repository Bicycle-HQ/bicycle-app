import Base
import Foundation

/// The repo `.env` wins, then the process environment, then `~/.canvas-mac/.env`.
public enum CredentialSources {
    /// The repo path is the working directory, not the selected board's.
    public static func standard(repoPath: String = FileManager.default.currentDirectoryPath) -> [[String: String]] {
        let dotEnv = DotEnv.parse(
            at: URL(fileURLWithPath: repoPath, isDirectory: true).appendingPathComponent(".env"))
        let machine = DotEnv.parse(at: VoiceCredential.machineWideFile)
        return [dotEnv, ProcessInfo.processInfo.environment, machine]
    }

    /// Within a source the OAuth token wins.
    public static func claude(in sources: [[String: String]]) -> VoiceCredential? {
        for source in sources {
            for name in ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"] {
                guard let raw = source[name] else { continue }
                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty else { continue }
                return VoiceCredential(
                    kind: name == "CLAUDE_CODE_OAUTH_TOKEN" ? .claudeOAuth : .anthropicAPIKey,
                    token: token)
            }
        }
        return nil
    }

    public static func claudeSubscription(in sources: [[String: String]]) -> VoiceCredential? {
        for source in sources {
            guard let raw = source["CLAUDE_CODE_OAUTH_TOKEN"] else { continue }
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { return VoiceCredential(kind: .claudeOAuth, token: token) }
        }
        return nil
    }

    public static func openAIKey(in sources: [[String: String]]) -> VoiceCredential? {
        for source in sources {
            guard let token = source["OPENAI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else { continue }
            return VoiceCredential(kind: .openAIAPIKey, token: token)
        }
        return nil
    }
}
