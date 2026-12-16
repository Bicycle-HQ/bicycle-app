import Foundation

/// Which canceller stands between the microphone and the recogniser.
/// Apple's voice processing gates the near end during replies, so LocalVQE modes turn it (and its AGC) off.
public enum EchoCancellerChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// `AVAudioInputNode.setVoiceProcessingEnabled(true)`.
    case apple
    /// LocalVQE v1.4-AEC, fed our own TTS output as the far-end reference.
    case localvqe
    /// LocalVQE v1.2 joint AEC, noise suppression and dereverberation (v1.3 was too slow on an 8 GB M1).
    case localvqeJoint = "localvqe-joint"
    /// LocalVQE v1.4-AEC then VoxLock, which removes other voices. Settings offers this instead of the two above.
    case localvqeVoxLock = "localvqe-voxlock"
    /// Apple's voice processing then VoxLock. Settings row only (asr/echoCanceller = apple-voxlock).
    case appleVoxLock = "apple-voxlock"

    public var displayName: String {
        switch self {
        case .apple: return "Apple"
        case .localvqe: return "AEC only"
        case .localvqeJoint: return "AEC + noise"
        case .localvqeVoxLock: return "AEC + voice isolation"
        case .appleVoxLock: return "Apple + voice isolation"
        }
    }

    public var consequence: String {
        switch self {
        case .apple:
            return "macOS handles echo, and also cleans up noise and levels. It mutes the "
                + "microphone while Bicycle is speaking, so you cannot interrupt a reply by "
                + "talking over the speakers — only with headphones."
        case .localvqe:
            return "Bicycle removes its own reply so you can interrupt out loud, while "
                + "leaving background noise and room sound unchanged. Automatic gain is off."
        case .localvqeJoint:
            return "Bicycle removes its own reply, background noise and room reverb. It uses "
                + "more CPU than AEC only, and automatic gain remains off."
        case .localvqeVoxLock:
            return "Bicycle removes its own reply and other people's voices, so only yours "
                + "reaches it. Tuned for English. Uses more CPU than AEC only."
        case .appleVoxLock:
            return "macOS handles echo and noise, then Bicycle removes other people's voices."
        }
    }

    public var usesAppleVoiceProcessing: Bool { self == .apple || self == .appleVoxLock }

    /// `CANVAS_AEC` overrides the setting for measurement. An unrecognised value falls back to the setting.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        setting: EchoCancellerChoice
    ) -> EchoCancellerChoice {
        guard let raw = environment["CANVAS_AEC"] else { return setting }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return EchoCancellerChoice(rawValue: cleaned) ?? setting
    }
}
