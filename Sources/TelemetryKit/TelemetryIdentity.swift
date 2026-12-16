import CryptoKit
import Foundation
import IOKit

/// `deviceId` hashes the IOPlatformUUID so the hardware UUID never leaves the Mac.
public struct TelemetryIdentity: Sendable {

    public struct FallbackStore: Sendable {
        public var load: @Sendable () -> String?
        public var save: @Sendable (String) -> Void

        public init(load: @escaping @Sendable () -> String?, save: @escaping @Sendable (String) -> Void) {
            self.load = load
            self.save = save
        }

        public static let userDefaults = FallbackStore(
            load: { UserDefaults.standard.string(forKey: "telemetry.fallbackDeviceUUID") },
            save: { UserDefaults.standard.set($0, forKey: "telemetry.fallbackDeviceUUID") })
    }

    public static let processSessionId = UUID()

    public let deviceId: String
    public let sessionId: UUID

    public init(
        platformUUID: () -> String? = TelemetryIdentity.platformUUID,
        fallback: FallbackStore = .userDefaults,
        sessionId: UUID = TelemetryIdentity.processSessionId
    ) {
        let source: String
        if let uuid = platformUUID(), !uuid.isEmpty {
            source = uuid
        } else if let stored = fallback.load(), !stored.isEmpty {
            source = stored
        } else {
            source = UUID().uuidString
            fallback.save(source)
        }
        deviceId = String(Self.sha256Hex("saral-telemetry-v1:" + source).prefix(32))
        self.sessionId = sessionId
    }

    public static func platformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let property = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)
        return property?.takeRetainedValue() as? String
    }

    /// Salted with this device's id so the same path cannot be matched across devices. Never send the path.
    public func hashRepo(_ path: String) -> String {
        String(Self.sha256Hex("saral-repo-v1:" + deviceId + ":" + path).prefix(16))
    }

    public func resourceAttributes(
        serviceVersion: String,
        build: String,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        debug: Bool
    ) -> [TelemetryAttribute] {
        [
            TelemetryAttribute("service.name", .string("saral-mac")),
            TelemetryAttribute("service.version", .string(serviceVersion)),
            TelemetryAttribute("build", .string(build)),
            TelemetryAttribute("os.version", .string(osVersion)),
            TelemetryAttribute("device.id", .string(deviceId)),
            // Becomes the Prometheus `instance` label, so each Mac's metrics are their own series.
            TelemetryAttribute("service.instance.id", .string(deviceId)),
            TelemetryAttribute("app.session.id", .string(sessionId.uuidString.lowercased())),
            TelemetryAttribute("debug", .bool(debug)),
            // Same key the backend stamps, so one Grafana filter splits prod from dev.
            TelemetryAttribute("deployment.environment", .string(debug ? "development" : "production")),
        ]
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
