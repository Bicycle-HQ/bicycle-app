import Base
import Foundation
import Runtime

/// `SHOW_ONBOARDING` is read from the environment, then the two `.env` files the credentials come from.
extension AppSettings {
    /// Bump when the flow changes enough to show it again.
    static let onboardingVersion = 2
    static let onboardingCompletedKey = "onboardingCompletedVersion"

    /// `true`: show every launch, never write the row; `false`: never show.
    static var onboardingOverride: Bool? {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let sources = [ProcessInfo.processInfo.environment,
                       DotEnv.parse(at: cwd.appendingPathComponent(".env")),
                       DotEnv.parse(at: VoiceCredential.machineWideFile)]
        guard let raw = sources.lazy.compactMap({ $0["SHOW_ONBOARDING"] }).first else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes": return true
        case "0", "false", "no": return false
        default: return nil
        }
    }

    static var onboardingCompletedVersion: Int? {
        guard let raw = try? shared.value(.app, onboardingCompletedKey) else { return nil }
        return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Someone who already has boards is not new: the row is written silently.
    static func shouldShowOnboarding(boardsExist: Bool) -> Bool {
        if let forced = onboardingOverride { return forced }
        guard let done = onboardingCompletedVersion else {
            if boardsExist {
                markOnboardingComplete()
                return false
            }
            return true
        }
        return done < onboardingVersion
    }

    static func markOnboardingComplete() {
        guard onboardingOverride != true else { return }
        try? shared.set(.app, onboardingCompletedKey, String(onboardingVersion))
    }
}
