import Foundation
import Base

extension ModelCatalog {
    /// Empty for the custom endpoint, which keeps its text box.
    public static func voiceOptions(for choice: VoiceModelChoice) -> [ModelOption] {
        switch choice {
        case .claudeHaiku: return claudeVoice
        case .gpt41MiniAPI: return openAIAPIVoice
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT: return chatGPTVoice
        case .customEndpoint: return []
        case .cursorAgent: return cursorVoice
        }
    }

    public static func cardOptions(for route: AuthoringRoute) -> [ModelOption] {
        switch route {
        case .claudeAccount: return claudeCards
        case .chatGPTAccount: return chatGPTCards
        case .customEndpoint: return []
        }
    }
}
