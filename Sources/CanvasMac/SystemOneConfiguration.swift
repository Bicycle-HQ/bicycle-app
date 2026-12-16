import Base
import Runtime
import Decide
import Work
import Foundation
import Security

/// Machine-wide, never per board: a board's `.env` must not gain a routing provider or credential.
enum SystemOneProvider: String, CaseIterable {
    case canvasDefault
    case custom

    var displayName: String {
        switch self {
        case .canvasDefault: return "Bicycle default"
        case .custom: return "Custom provider"
        }
    }
}

/// The token lives in the login Keychain so the settings database never holds a credential.
struct SystemOneConfiguration {
    static let providerKey = DecisionRoute.storageKey
    static let endpointKey = DecisionRoute.endpointKey
    static let modelKey = DecisionRoute.modelKey

    let provider: SystemOneProvider
    let customEndpoint: String
    let customModel: String

    static var current: SystemOneConfiguration {
        let settings = AppSettings.shared
        let provider = (try? settings.value(.agent, providerKey))
            .flatMap(SystemOneProvider.init(rawValue:)) ?? .canvasDefault
        return SystemOneConfiguration(
            provider: provider,
            customEndpoint: (try? settings.value(.agent, endpointKey)) ?? "",
            customModel: (try? settings.value(.agent, modelKey)) ?? ""
        )
    }

    /// `nil` while the own endpoint's URL or model is missing; callers then skip System One.
    var resolvedEndpoint: JevEndpoint? {
        SystemOneRoute.resolve(route: DecisionRoute(stored: provider.rawValue),
                               customEndpoint: customEndpoint, customModel: customModel,
                               customKey: provider == .custom ? SystemOneKey(lane: .custom).load() : nil)
    }
}

struct SystemOneKey {
    enum Lane: String {
        case custom = "custom-api-key"
    }

    private static let service = "com.canvas.system-one"
    private let lane: Lane

    init(lane: Lane) { self.lane = lane }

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

    func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: lane.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var isStored: Bool { load() != nil }

    func save(_ value: String) throws {
        let data = Data(value.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard !data.isEmpty else { throw StoreError.empty }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: lane.rawValue,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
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

    func clear() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: lane.rawValue,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StoreError.unavailable
        }
    }
}
