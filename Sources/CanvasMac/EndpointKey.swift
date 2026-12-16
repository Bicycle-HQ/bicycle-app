import Foundation
import Security

/// In the app target so Core never holds secret storage; not in settings JSON, which is unencrypted.
struct EndpointKey {

    /// Two items because the lanes may point at different hosts; one shared host uses the authoring key.
    enum Lane: String {
        case authoring = "api-key"
        /// Same service name as before so an existing key stays the authoring one.
        case voice = "voice-api-key"
    }

    let lane: Lane

    init(lane: Lane = .authoring) { self.lane = lane }

    private static let service = "com.canvas.voice.custom-provider"
    private var account: String { lane.rawValue }

    enum StoreError: Error, LocalizedError {
        case empty
        case unavailable

        var errorDescription: String? {
            switch self {
            case .empty: return "The key is empty."
            case .unavailable: return "The Keychain would not store the key."
            }
        }
    }

    /// A blank value is absence, not a credential (else an opaque 401).
    func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func resolve(for lane: Lane, sharing: Bool) -> String? {
        if lane == .voice && sharing { return EndpointKey(lane: .authoring).load() }
        return EndpointKey(lane: lane).load()
    }

    /// Settings needs only this bit and must never hold the key itself.
    var isStored: Bool { load() != nil }

    func save(_ key: String) throws {
        let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard !data.isEmpty else { throw StoreError.empty }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // Usable while locked by background jobs, but never synced to iCloud.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            for (key, value) in attributes { item[key] = value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw StoreError.unavailable
            }
        } else if status != errSecSuccess {
            throw StoreError.unavailable
        }
    }

    /// `errSecItemNotFound` is success.
    func clear() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StoreError.unavailable
        }
    }
}
