import Base
import Runtime
import Stage
import Work
import Foundation

// No provider or model names for what Canvas runs; `displayName` stays for traces.

extension ASRModelChoice {
    var settingsLabel: String {
        switch self {
        case .bicycleCloud: "Bicycle Cloud"
        case .eou: "On this Mac, English"
        case .nemotron: "On this Mac, multilingual"
        case .parakeet: "On this Mac, batch"
        }
    }

    var settingsConsequence: String {
        switch self {
        case .bicycleCloud:
            "Streams your speech to Bicycle Cloud. English only. Nothing to download."
        case .eou:
            "Runs on this Mac. Nothing you say leaves it. English only: another language still "
                + "produces fluent-looking text, just wrong."
        case .nemotron:
            "Runs on this Mac. Nothing you say leaves it. Follows many languages; needs an Apple "
                + "Silicon Mac."
        case .parakeet:
            "Runs on this Mac. Nothing you say leaves it. Slower to show words than the streaming "
                + "choices. Change which batch model on the Developer page."
        }
    }
}

extension SpeechModel {
    var settingsLabel: String {
        switch id {
        case SpeechModelCatalog.streamingEou.id: "English recognition"
        case SpeechModelCatalog.streamingNemotron.id: "Multilingual recognition"
        case "parakeet-v3": "Multilingual recognition, batch"
        case "parakeet-v2": "English recognition, batch"
        default: displayName
        }
    }
}

extension TTSEngineChoice {
    var settingsLabel: String {
        switch self {
        case .bicycle: "Bicycle Cloud"
        case .pocket: "On this Mac, natural"
        case .system: "On this Mac, instant"
        }
    }

    var settingsConsequence: String {
        switch self {
        case .bicycle:
            "Higher-quality voices from Bicycle Cloud. Needs the network; Bicycle falls back to the "
                + "instant voice if Bicycle Cloud is unavailable."
        case .pocket:
            "Sounds natural. Needs a one-time download and a moment to load; Bicycle uses the "
                + "instant voice, and says so, until it is ready."
        case .system:
            "Starts speaking immediately. Sounds like a system voice."
        }
    }
}

extension EchoCancellerChoice {
    /// `.localvqe` and `.localvqeJoint` stay valid stored values but are not offered.
    static let settingsChoices: [EchoCancellerChoice] = [.apple, .appleVoxLock]

    /// A saved `.localvqe`/`.localvqeJoint` runs as `.localvqeVoxLock`; the stored value is not rewritten on load.
    var offeredInSettings: EchoCancellerChoice {
        switch self {
        case .localvqe, .localvqeJoint, .localvqeVoxLock: .appleVoxLock
        case .apple, .appleVoxLock: self
        }
    }

    var settingsLabel: String {
        switch self {
        case .apple: "Apple echo cancellation"
        case .localvqe: "Remove echo"
        case .localvqeJoint: "Remove echo and noise (experimental)"
        case .localvqeVoxLock: "Remove echo and other voices (beta)"
        case .appleVoxLock: "Apple echo cancellation + only my voice"
        }
    }

    var settingsConsequence: String {
        switch self {
        case .apple:
            "macOS handles echo, noise and levels. It mutes the microphone while Bicycle speaks, "
                + "so you can interrupt a reply out loud only with headphones."
        case .localvqe:
            "Bicycle removes its own reply so you can interrupt out loud. Background noise and room "
                + "sound are left as they are."
        case .localvqeJoint:
            "Bicycle removes its own reply, background noise and room echo, so you can interrupt "
                + "out loud. Uses more CPU than Standard."
        case .localvqeVoxLock:
            "Bicycle removes its own reply and other people's voices, so only your voice reaches "
                + "Bicycle and you can interrupt out loud. Tuned for English. Uses more CPU than Standard."
        case .appleVoxLock:
            "macOS handles echo, noise and levels, then Bicycle removes other people's voices."
        }
    }
}

extension ConversationRoute {
    var consequence: String {
        switch self {
        case .bicycleCloud: "Bicycle Cloud picks and updates the model."
        case .claudeAccount: "Uses your connected Claude account or Anthropic API key."
        case .chatGPTAccount: "Uses your connected ChatGPT account."
        case .openAIAPIKey: "Uses an OpenAI API key."
        case .ownEndpoint: "Your host must speak the OpenAI chat/completions API."
        case .cursorAccount:
            "Uses the local cursor-agent CLI and your Cursor login. Run permissions are "
                + "under Background agent."
        }
    }
}

extension IslandRoute {
    var consequence: String {
        switch self {
        case .bicycleCloud: "Bicycle Cloud picks and updates the model."
        case .claudeAccount: "Spends the Claude token in ~/.canvas-mac/.env."
        case .chatGPTAccount: "Spends the connected ChatGPT subscription."
        case .ownEndpoint:
            "Your host must speak the OpenAI chat/completions API. The whole prompt is re-read on "
                + "every island, because this shape has no prompt cache."
        }
    }
}
