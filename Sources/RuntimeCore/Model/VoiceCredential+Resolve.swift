import Foundation
import Base

extension VoiceCredential {

    /// Fixed order, so a machine with several keys resolves the same way every time.
    private static let lookupOrder: [(String, Kind)] = [
        ("CLAUDE_CODE_OAUTH_TOKEN", .claudeOAuth),
        ("ANTHROPIC_API_KEY", .anthropicAPIKey),
        ("OPENAI_API_KEY", .openAIAPIKey),
    ]

    /// `.env` beats the environment: a per-project file is more deliberate than an ambient global key.
    public static func resolve(environment: [String: String], dotEnv: [String: String],
                               fallbackDotEnv: [String: String] = [:]) -> VoiceCredential? {
        // The machine-wide fallback comes last.
        for source in [dotEnv, environment, fallbackDotEnv] {
            for (name, kind) in lookupOrder {
                guard let raw = source[name] else { continue }
                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                // A declared-but-blank key is absence, not a credential; otherwise it becomes an opaque 401.
                guard !token.isEmpty else { continue }
                return VoiceCredential(kind: kind, token: token)
            }
        }
        return nil
    }

    public static var machineWideFile: URL {
        SupportDirectories.supportDirectory.appendingPathComponent(".env")
    }

    /// Returns the kind, not the credential, so Settings cannot render the secret.
    public static func kindStored(in fileURL: URL) -> Kind? {
        resolve(environment: [:], dotEnv: [:], fallbackDotEnv: DotEnv.parse(at: fileURL))?.kind
    }

    public static func resolve(repoPath: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> VoiceCredential? {
        let dotEnvURL = URL(fileURLWithPath: repoPath, isDirectory: true).appendingPathComponent(".env")
        return resolve(environment: environment,
                       dotEnv: DotEnv.parse(at: dotEnvURL),
                       fallbackDotEnv: DotEnv.parse(at: machineWideFile))
    }

    /// Model choice must use this so an ambient Claude token cannot shadow an explicit OpenAI selection.
    public static func resolve(
        for modelChoice: VoiceModelChoice,
        repoPath: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> VoiceCredential? {
        let repo = DotEnv.parse(at: URL(fileURLWithPath: repoPath, isDirectory: true).appendingPathComponent(".env"))
        let machine = DotEnv.parse(at: machineWideFile)
        let kinds: [Kind]
        switch modelChoice {
        case .claudeHaiku: kinds = [.claudeOAuth, .anthropicAPIKey]
        case .gpt41MiniAPI: kinds = [.openAIAPIKey]
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT:
            return nil // supplied by ChatGPTVoiceAccount
        case .customEndpoint:
            return nil // supplied by the Keychain, with the base URL beside it
        case .cursorAgent:
            return nil // supplied when cursor-agent is on disk
        }
        for source in [repo, environment, machine] {
            for (name, kind) in lookupOrder where kinds.contains(kind) {
                guard let raw = source[name] else { continue }
                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !token.isEmpty { return VoiceCredential(kind: kind, token: token) }
            }
        }
        return nil
    }
}
