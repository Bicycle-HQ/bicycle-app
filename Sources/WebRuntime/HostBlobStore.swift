import Base
import Foundation

/// Keys are checked here, so the host never sees an invalid one.
public struct HostBlobStore: BlobStore {
    let bridge: HostBridge

    public init(bridge: HostBridge) {
        self.bridge = bridge
    }

    public func read(_ key: String) async throws -> Data? {
        let key = try BlobKey.checked(key)
        let reply = try await bridge.call("blob.read", ["key": .string(key)])
        guard let encoded = reply["data"], encoded != .null else { return nil }
        guard let text = encoded.stringValue, let data = Data(base64Encoded: text) else {
            throw HostCallError.badReply(op: "blob.read", reason: "data is not base64")
        }
        return data
    }

    public func write(_ data: Data, key: String) async throws {
        let key = try BlobKey.checked(key)
        _ = try await bridge.call("blob.write", ["key": .string(key), "data": .string(data.base64EncodedString())])
    }

    public func delete(_ key: String) async throws {
        let key = try BlobKey.checked(key)
        _ = try await bridge.call("blob.delete", ["key": .string(key)])
    }

    public func list(prefix: String) async throws -> [String] {
        struct Keys: Decodable { var keys: [String] }
        return try await bridge.call("blob.list", ["prefix": .string(prefix)], as: Keys.self).keys.sorted()
    }
}
