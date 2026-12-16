import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TelemetryKit

/// Device identity and the closed event vocabulary.
struct IdentityAndEventTests {

    static func noStore() -> TelemetryIdentity.FallbackStore {
        .init(load: { nil }, save: { _ in })
    }

    @Test func deviceIdIsStableForTheSameUUIDAndDiffersOtherwise() {
        let a = TelemetryIdentity(platformUUID: { "1111-AAAA" }, fallback: Self.noStore())
        let b = TelemetryIdentity(platformUUID: { "1111-AAAA" }, fallback: Self.noStore())
        let c = TelemetryIdentity(platformUUID: { "2222-BBBB" }, fallback: Self.noStore())
        #expect(a.deviceId == b.deviceId)
        #expect(a.deviceId != c.deviceId)
        #expect(a.deviceId.count == 32)
        let expected = SHA256.hash(data: Data("saral-telemetry-v1:1111-AAAA".utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(32)
        #expect(a.deviceId == String(expected))
        #expect(!a.deviceId.contains("1111"))
    }

    @Test func fallbackIdIsPersistedAndReused() {
        let stored = Mutex<String?>(nil)
        let store = TelemetryIdentity.FallbackStore(
            load: { stored.withLock { $0 } },
            save: { value in stored.withLock { $0 = value } })
        let first = TelemetryIdentity(platformUUID: { nil }, fallback: store)
        #expect(stored.withLock { $0 } != nil)
        let second = TelemetryIdentity(platformUUID: { nil }, fallback: store)
        #expect(first.deviceId == second.deviceId)
        let other = TelemetryIdentity(platformUUID: { nil }, fallback: Self.noStore())
        #expect(other.deviceId != first.deviceId)
        #expect(first.deviceId.count == 32)
    }

    @Test func sessionIdIsPerProcess() {
        let a = TelemetryIdentity(platformUUID: { "x" }, fallback: Self.noStore())
        let b = TelemetryIdentity(platformUUID: { "x" }, fallback: Self.noStore())
        #expect(a.sessionId == b.sessionId)
        #expect(a.sessionId == TelemetryIdentity.processSessionId)
    }

    @Test func repoHashIsSaltedAndNeverThePath() {
        let a = TelemetryIdentity(platformUUID: { "1" }, fallback: Self.noStore())
        let b = TelemetryIdentity(platformUUID: { "2" }, fallback: Self.noStore())
        let path = "/Users/x/acme-private"
        #expect(a.hashRepo(path) == a.hashRepo(path))
        #expect(a.hashRepo(path) != a.hashRepo("/Users/x/other"))
        #expect(a.hashRepo(path) != b.hashRepo(path))
        #expect(!a.hashRepo(path).contains("acme"))
        #expect(a.hashRepo(path).allSatisfy { $0.isHexDigit })
    }

    @Test func resourceAttributes() {
        let id = TelemetryIdentity(platformUUID: { "1" }, fallback: Self.noStore())
        let attributes = id.resourceAttributes(serviceVersion: "1.2.3", build: "45", osVersion: "15.5", debug: true)
        let map = Dictionary(uniqueKeysWithValues: attributes.map { ($0.key, $0.value) })
        #expect(map["service.name"] == .string("saral-mac"))
        #expect(map["service.version"] == .string("1.2.3"))
        #expect(map["build"] == .string("45"))
        #expect(map["os.version"] == .string("15.5"))
        #expect(map["device.id"] == .string(id.deviceId))
        #expect(map["service.instance.id"] == .string(id.deviceId))
        #expect(map["app.session.id"] == .string(id.sessionId.uuidString.lowercased()))
        #expect(map["debug"] == .bool(true))
        #expect(map["deployment.environment"] == .string("development"))
        let release = id.resourceAttributes(serviceVersion: "1", build: "1", osVersion: "15", debug: false)
        #expect(release.first { $0.key == "deployment.environment" }?.value == .string("production"))
    }

    @Test func errorCodeAcceptsOnlyTheClosedAlphabet() {
        #expect(ErrorCode("asr.timeout_2").rawValue == "asr.timeout_2")
        #expect(ErrorCode("a").rawValue == "a")
        #expect(ErrorCode(String(repeating: "a", count: 64)).rawValue.count == 64)
        #expect(ErrorCode(String(repeating: "a", count: 65)).rawValue == ErrorCode.invalid)
        #expect(ErrorCode("").rawValue == ErrorCode.invalid)
        #expect(ErrorCode("Timeout").rawValue == ErrorCode.invalid)
        #expect(ErrorCode("file /Users/x/acme").rawValue == ErrorCode.invalid)
        #expect(ErrorCode("bad-dash").rawValue == ErrorCode.invalid)
        #expect(ErrorCode.isValid("ok.code_1"))
        #expect(!ErrorCode.isValid("no way"))
    }
}
