import Base
import Foundation
import Runtime
import Security
import SettingsKit

/// Never refreshes the session: Supabase refresh tokens are single use, so a refresh here would sign the app out.
/// Cloud without a valid sign-in is blocked; the route never switches to another voice.
struct VoiceRoute {
    enum Kind: String {
        case local = "bicycle-local"
        case cloud = "bicycle-cloud"
        case blocked
    }

    let kind: Kind
    let engine: TTSEngineChoice
    let voice: String
    let note: String?
    let reason: String?
    /// Never printed.
    let token: String?

    static let keychainService = "com.canvas.saral.account"
    static let keychainAccount = "session"
    static let expiryMargin: TimeInterval = 120
    static let keychainTimeout: TimeInterval = 60

    static func detect(settings: VoiceTuningSettings, override: TTSEngineChoice? = nil) -> VoiceRoute {
        let engine = override ?? settings.ttsEngine
        switch engine {
        case .pocket:
            if override == .pocket || PocketTTSModelFiles.isComplete() {
                return VoiceRoute(kind: .local, engine: .pocket, voice: PocketTTSVoice.resolve(settings.ttsVoice),
                                  note: nil, reason: nil, token: nil)
            }
            return cloud(voice: BicycleCloudVoice.defaultID,
                         note: "PocketTTS is chosen but its model is not downloaded")
        case .system:
            if override == .system {
                return VoiceRoute(kind: .local, engine: .system, voice: "system-default",
                                  note: nil, reason: nil, token: nil)
            }
            return cloud(voice: BicycleCloudVoice.defaultID, note: nil)
        case .bicycle:
            // The stored voice names a cloud voice only when cloud was chosen.
            let voice = settings.ttsEngine == .bicycle
                ? BicycleCloudVoice.resolve(settings.ttsVoice) : BicycleCloudVoice.defaultID
            return cloud(voice: voice, note: nil)
        }
    }

    private static func cloud(voice: String, note: String?) -> VoiceRoute {
        switch session() {
        case .success(let token):
            return VoiceRoute(kind: .cloud, engine: .bicycle, voice: voice, note: note, reason: nil, token: token)
        case .failure(let failure):
            return VoiceRoute(kind: .blocked, engine: .bicycle, voice: voice, note: note,
                              reason: failure.reason, token: nil)
        }
    }

    struct SessionFailure: Error { let reason: String }

    /// `SARAL_ACCESS_TOKEN` wins: Bicycle passes a fresh one when it launches an agent.
    static func session() -> Result<String, SessionFailure> {
        let environment = ProcessInfo.processInfo.environment[BicycleAuthorization.environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !environment.isEmpty { return .success(environment) }

        // The first read may show a Keychain prompt, which blocks until answered; give up after a minute.
        let box = KeychainRead()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.run()
            done.signal()
        }
        guard done.wait(timeout: .now() + keychainTimeout) == .success else {
            return .failure(SessionFailure(reason: "Keychain prompt timed out"))
        }
        switch box.status {
        case errSecSuccess: break
        case errSecItemNotFound:
            return .failure(SessionFailure(reason: "not signed in to Bicycle on this Mac (no Keychain session)"))
        default:
            return .failure(SessionFailure(reason: "could not read the Bicycle sign-in from the Keychain (status \(box.status))"))
        }
        guard let data = box.data, let session = try? JSONDecoder().decode(SupabaseSession.self, from: data) else {
            return .failure(SessionFailure(reason: "Keychain session is unreadable"))
        }
        guard session.expiresAt.timeIntervalSinceNow >= expiryMargin else {
            return .failure(SessionFailure(
                reason: "Bicycle sign-in token has expired; open Bicycle once so it refreshes, then rerun"))
        }
        return .success(session.accessToken)
    }

    /// Never the token.
    func json(narrator: String) -> OrderedJSON {
        var pairs: [(String, OrderedJSON)] = [
            ("route", .string(kind.rawValue)),
            ("engine", .string(engine.rawValue)),
            ("voice", .string(voice)),
            ("narrator", .string(narrator)),
        ]
        if let note { pairs.append(("note", .string(note))) }
        switch kind {
        case .cloud:
            pairs.append(("base_url", .string(FastMode.baseURL)))
        case .blocked:
            pairs.append(("reason", .optional(reason)))
            pairs.append(("options", .array([
                .string("open Bicycle (it refreshes the sign-in) and rerun"),
                .string("sign in to Bicycle Cloud in Bicycle's settings"),
            ])))
        case .local:
            break
        }
        return .object(pairs)
    }
}

private final class KeychainRead: @unchecked Sendable {
    var status: OSStatus = errSecItemNotFound
    var data: Data?

    func run() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: VoiceRoute.keychainService,
            kSecAttrAccount as String: VoiceRoute.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        status = SecItemCopyMatching(query as CFDictionary, &result)
        data = result as? Data
    }
}
