import Base
import Runtime
import Foundation

/// Holds an in-memory snapshot so a voice turn reads settings without a database trip. Writes go one key at a
/// time and refresh the snapshot; the snapshot is never written back, so a stale pane cannot save over another.
public final class SettingsService: @unchecked Sendable {

    private let store: SettingsStore
    private let lock = NSLock()
    private var cached: VoiceTuningSettings
    private var observers: [@Sendable () -> Void] = []

    public init(store: SettingsStore) throws {
        self.store = store
        self.cached = try Self.assemble(from: store)
    }

    public var settings: VoiceTuningSettings {
        lock.lock(); defer { lock.unlock() }
        return cached
    }

    public var asr: ASRConfig { ASRConfig(settings) }
    public var tts: TTSConfig { TTSConfig(settings) }
    public var voiceLLM: VoiceLLMConfig { VoiceLLMConfig(settings) }
    public var authoringLLM: AuthoringLLMConfig { AuthoringLLMConfig(settings) }
    public var agent: AgentConfig { AgentConfig(settings) }
    public var app: AppConfig { AppConfig(settings) }

    // MARK: - Writing

    public func set(_ domain: SettingsDomain, _ key: String, _ value: String) throws {
        try store.set(domain, key, value)
        try refresh()
    }

    public func set(_ domain: SettingsDomain, _ key: String, _ value: Bool) throws {
        try set(domain, key, value ? "true" : "false")
    }

    public func set(_ domain: SettingsDomain, _ key: String, _ value: Int) throws {
        try set(domain, key, String(value))
    }

    public func value(_ domain: SettingsDomain, _ key: String) throws -> String? {
        try store.string(domain, key)
    }

    public func remove(_ domain: SettingsDomain, _ key: String) throws {
        try store.remove(domain, key)
        try refresh()
    }

    /// Absent means ON.
    public static let telemetryEnabledKey = "telemetryEnabled"

    public var telemetryEnabled: Bool {
        guard let raw = try? value(.app, Self.telemetryEnabledKey) else { return true }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    public func setTelemetryEnabled(_ enabled: Bool) throws {
        try set(.app, Self.telemetryEnabledKey, enabled)
    }

    /// Absent means ON. Off keeps transcripts, prompts and replies out of traces.
    public static let traceTextEnabledKey = "traceTextEnabled"

    public var traceTextEnabled: Bool {
        guard let raw = try? value(.app, Self.traceTextEnabledKey) else { return true }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    public func setTraceTextEnabled(_ enabled: Bool) throws {
        try set(.app, Self.traceTextEnabledKey, enabled)
    }

    /// Writes every key the domain owns in one transaction, and no key of any other domain.
    public func replace(_ domain: SettingsDomain, with rows: [String: String]) throws {
        try store.setAll(rows.map { (domain, $0.key, $0.value) })
        try refresh()
    }

    public func replace(_ config: ASRConfig) throws { try replace(.asr, with: config.rows) }
    public func replace(_ config: TTSConfig) throws { try replace(.tts, with: config.rows) }
    public func replace(_ config: VoiceLLMConfig) throws {
        try replace(.voiceLLM, with: config.rows)
    }
    public func replace(_ config: AuthoringLLMConfig) throws {
        try replace(.authoringLLM, with: config.rows)
    }
    public func replace(_ config: AgentConfig) throws { try replace(.agent, with: config.rows) }
    public func replace(_ config: AppConfig) throws { try replace(.app, with: config.rows) }

    public func onChange(_ observer: @escaping @Sendable () -> Void) {
        lock.lock(); observers.append(observer); lock.unlock()
    }

    private func refresh() throws {
        let fresh = try Self.assemble(from: store)
        lock.lock(); cached = fresh; let notify = observers; lock.unlock()
        for observer in notify { observer() }
    }

    private static func assemble(from store: SettingsStore) throws -> VoiceTuningSettings {
        let all = try store.everything()
        return VoiceTuningSettings(
            asr: ASRConfig(rows: all[.asr] ?? [:]),
            tts: TTSConfig(rows: all[.tts] ?? [:]),
            voiceLLM: VoiceLLMConfig(rows: all[.voiceLLM] ?? [:]),
            authoringLLM: AuthoringLLMConfig(rows: all[.authoringLLM] ?? [:]),
            agent: AgentConfig(rows: all[.agent] ?? [:]),
            app: AppConfig(rows: all[.app] ?? [:])
        )
    }

    // MARK: - The move from JSON

    /// Imports only when the database is empty. The JSON file is kept so a downgrade still finds its settings.
    @discardableResult
    public func importJSONIfNeeded(from url: URL) throws -> Bool {
        guard try store.isEmpty(),
              let data = try? Data(contentsOf: url),
              let imported = try? JSONDecoder().decode(VoiceTuningSettings.self, from: data)
        else { return false }

        try store.setAll(
            ASRConfig(imported).rows.map { (SettingsDomain.asr, $0.key, $0.value) }
                + TTSConfig(imported).rows.map { (SettingsDomain.tts, $0.key, $0.value) }
                + VoiceLLMConfig(imported).rows.map { (SettingsDomain.voiceLLM, $0.key, $0.value) }
                + AuthoringLLMConfig(imported).rows
                    .map { (SettingsDomain.authoringLLM, $0.key, $0.value) }
                + AgentConfig(imported).rows.map { (SettingsDomain.agent, $0.key, $0.value) }
                + AppConfig(imported).rows.map { (SettingsDomain.app, $0.key, $0.value) }
        )
        try refresh()
        return true
    }

    public static func standard() throws -> SettingsService {
        let service = try SettingsService(store: SettingsStore(path: SettingsStore.defaultPath))
        try service.importJSONIfNeeded(from: VoiceTuningStore().url)
        return service
    }
}
