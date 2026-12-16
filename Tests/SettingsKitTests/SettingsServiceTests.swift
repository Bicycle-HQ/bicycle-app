import Base
import Runtime
import Foundation
import Testing
@testable import SettingsKit

/// What the app holds: six configs, a snapshot, and per-key writes.
struct SettingsServiceTests {

    static func service() throws -> SettingsService {
        try SettingsService(store: SettingsStore.inMemory())
    }

    static func writeJSON(_ settings: VoiceTuningSettings) throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("settings-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("voice-tuning.json")
        try JSONEncoder().encode(settings).write(to: url)
        return url
    }

    // MARK: - A fresh database

    @Test("an empty database gives the same settings a fresh install gets")
    func emptyDatabaseGivesFreshDefaults() throws {
        #expect(try Self.service().settings == VoiceTuningSettings(firstChunkCharacters: 80))
    }

    // MARK: - Writing one key

    @Test("writing one key changes that key and nothing else")
    func writingOneKeyChangesOnlyIt() throws {
        let service = try Self.service()
        try service.set(.voiceLLM, "voiceEndpointModel", "mercury-2.5")
        try service.set(.authoringLLM, "authoringModel", "claude-opus-5")

        // The pane that erased the endpoint twice, doing its own job.
        try service.set(.agent, "backgroundPermissionMode", "inherit")

        #expect(service.settings.voiceEndpointModel == "mercury-2.5")
        #expect(service.settings.authoringModel == "claude-opus-5")
        #expect(service.settings.backgroundPermissionMode == .inherit)
    }

    /// The write refreshes the snapshot.
    @Test("the snapshot follows the write immediately")
    func snapshotFollowsTheWrite() throws {
        let service = try Self.service()
        #expect(service.voiceLLM.voiceEndpointModel.isEmpty)
        try service.set(.voiceLLM, "voiceEndpointModel", "mercury-2.5")
        #expect(service.voiceLLM.voiceEndpointModel == "mercury-2.5")
    }

    @Test("a boundary-only preference round-trips without changing the voice snapshot")
    func boundaryOnlyPreferenceRoundTrips() throws {
        let service = try Self.service()
        let before = service.settings

        try service.set(.agent, "baseHarness", "codex")

        #expect(try service.value(.agent, "baseHarness") == "codex")
        #expect(service.settings == before)
    }

    /// Telemetry: a standalone `app` row, on when absent, off once saved off.
    @Test("the telemetry switch defaults on and round-trips")
    func telemetrySwitchRoundTrips() throws {
        let service = try Self.service()
        let before = service.settings
        #expect(service.telemetryEnabled)

        try service.setTelemetryEnabled(false)
        #expect(try service.value(.app, SettingsService.telemetryEnabledKey) == "false")
        #expect(!service.telemetryEnabled)
        try service.setTelemetryEnabled(true)
        #expect(service.telemetryEnabled)
        #expect(service.settings == before)
    }

    /// Three keys written one at a time, read back through the assembled settings.
    @Test("the working memory keys round-trip through the database")
    func workingMemoryKeysRoundTrip() throws {
        let service = try Self.service()
        try service.set(.app, "workingMemoryEffort", "high")
        try service.set(.app, "workingMemoryModel", "claude-sonnet-5")

        #expect(service.settings.workingMemoryEffort == "high")
        #expect(service.settings.workingMemoryModel == "claude-sonnet-5")

        try service.set(.app, "workingMemoryModel", "")
        #expect(service.settings.workingMemoryModel == nil)
    }

    @Test("the no-speech timeout updates the live settings snapshot")
    func noSpeechTimeoutUpdatesSnapshot() throws {
        let service = try Self.service()
        #expect(service.settings.noSpeechTimeoutSeconds == 60)

        try service.set(.app, "noSpeechTimeoutSeconds", 120)

        #expect(service.settings.noSpeechTimeoutSeconds == 120)
        #expect(service.app.noSpeechTimeoutSeconds == 120)
    }

    // MARK: - Replacing one config

    /// Editing one element changes only that element.
    @Test("replacing one config leaves every other config untouched")
    func replacingOneConfigLeavesOthers() throws {
        let service = try Self.service()
        try service.replace(AuthoringLLMConfig(
            authoringRoute: .customEndpoint, authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai"))
        try service.replace(VoiceLLMConfig(
            modelChoice: .customEndpoint, voiceEndpointModel: "gemma-4-26b-a4b-it",
            voiceEndpointBaseURL: "https://api.autoloops.ai/v1"))

        // Writing the voice lane again must not disturb the authoring lane.
        try service.replace(VoiceLLMConfig(modelChoice: .claudeHaiku))

        #expect(service.authoringLLM.authoringModel == "mercury-2.5")
        #expect(service.authoringLLM.authoringEndpointBaseURL == "https://api.inceptionlabs.ai")
        #expect(service.voiceLLM.modelChoice == .claudeHaiku)
    }

    // MARK: - The move from JSON

    @Test("an existing JSON file is imported once")
    func jsonIsImported() throws {
        let url = try Self.writeJSON(VoiceTuningSettings(
            firstChunkCharacters: 55,
            modelChoice: .customEndpoint,
            authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
            voiceEndpointModel: "gemma-4-26b-a4b-it",
            voiceEndpointBaseURL: "https://api.autoloops.ai/v1"
        ))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let service = try Self.service()
        #expect(try service.importJSONIfNeeded(from: url) == true)
        #expect(service.settings.firstChunkCharacters == 55)
        #expect(service.settings.voiceEndpointModel == "gemma-4-26b-a4b-it")
        #expect(service.settings.authoringEndpointBaseURL == "https://api.inceptionlabs.ai")
    }

    /// An import runs only into an empty table, so a second import is a no-op.
    @Test("importing twice changes nothing")
    func importingTwiceIsANoOp() throws {
        let url = try Self.writeJSON(VoiceTuningSettings(
            firstChunkCharacters: 40, authoringModel: "claude-opus-5"))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let service = try Self.service()
        #expect(try service.importJSONIfNeeded(from: url) == true)
        try service.set(.authoringLLM, "authoringModel", "mercury-2.5")

        #expect(try service.importJSONIfNeeded(from: url) == false,
                "the database is no longer empty, so there is nothing to import")
        #expect(service.settings.authoringModel == "mercury-2.5",
                "a second import must not undo a change made since the first")
    }

    /// The JSON file stays so a downgrade still finds its settings.
    @Test("the JSON file is still there after the import")
    func jsonSurvivesTheImport() throws {
        let url = try Self.writeJSON(VoiceTuningSettings(firstChunkCharacters: 80))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        try Self.service().importJSONIfNeeded(from: url)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("no JSON file at all is not an error")
    func missingJSONIsFine() throws {
        let absent = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("no-such-\(UUID().uuidString).json")
        #expect(try Self.service().importJSONIfNeeded(from: absent) == false)
    }

    /// A stale JSON file never overwrites existing settings.
    @Test("a populated database ignores the JSON entirely")
    func populatedDatabaseIgnoresJSON() throws {
        let url = try Self.writeJSON(VoiceTuningSettings(
            firstChunkCharacters: 40, authoringModel: "from-the-json"))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let service = try Self.service()
        try service.set(.authoringLLM, "authoringModel", "from-the-database")

        #expect(try service.importJSONIfNeeded(from: url) == false)
        #expect(service.settings.authoringModel == "from-the-database")
    }
}
