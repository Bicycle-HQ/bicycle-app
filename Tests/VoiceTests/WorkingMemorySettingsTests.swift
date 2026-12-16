import Foundation
import Testing
@testable import Base
@testable import Runtime

/// 's settings: the effort and model the memory manager uses.
@Suite("Working memory settings")
struct WorkingMemorySettingsTests {

    private static func tempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wm-settings-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("a fresh install has medium effort and no model")
    func defaults() {
        let fresh = VoiceTuningSettings(firstChunkCharacters: 40)
        #expect(fresh.workingMemoryEffort == "medium")
        #expect(fresh.workingMemoryModel == nil)

        let fromRows = AppConfig(rows: [:])
        #expect(fromRows.workingMemoryEffort == "medium")
        #expect(fromRows.workingMemoryModel == nil)
    }

    @Test("a stored xhigh effort for keeping the knowledge base current loads as high")
    func xhighLoadsAsHigh() throws {
        #expect(VoiceTuningSettings(firstChunkCharacters: 40, workingMemoryEffort: "xhigh").workingMemoryEffort == "high")
        let json = Data(#"{"firstChunkCharacters": 40, "workingMemoryEffort": "xhigh"}"#.utf8)
        #expect(try JSONDecoder().decode(VoiceTuningSettings.self, from: json).workingMemoryEffort == "high")
    }

    @Test("the two keys round-trip through the app config's string rows")
    func rowsRoundTrip() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40,
                                           workingMemoryEffort: "low",
                                           workingMemoryModel: "claude-sonnet-5")
        let rows = AppConfig(settings).rows
        #expect(rows["workingMemoryEffort"] == "low")
        #expect(rows["workingMemoryModel"] == "claude-sonnet-5")

        let back = AppConfig(rows: rows)
        #expect(back.workingMemoryEffort == "low")
        #expect(back.workingMemoryModel == "claude-sonnet-5")
    }

    @Test("an unset model is stored as an empty row and read back as nil")
    func emptyModelIsNil() {
        let rows = AppConfig(VoiceTuningSettings(firstChunkCharacters: 40)).rows
        #expect(rows["workingMemoryModel"] == "")
        #expect(AppConfig(rows: rows).workingMemoryModel == nil)
        #expect(AppConfig(rows: ["workingMemoryModel": "  "]).workingMemoryModel == nil)
    }

    @Test("the two keys survive the JSON store")
    func jsonRoundTrip() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40,
                                workingMemoryEffort: "high",
                                workingMemoryModel: "gpt-5.6-terra")
        )
        let loaded = VoiceTuningStore(directory: dir).load()
        #expect(loaded.workingMemoryEffort == "high")
        #expect(loaded.workingMemoryModel == "gpt-5.6-terra")
    }

    @Test("a settings file written before the keys existed decodes to the defaults")
    func olderFileDecodesToDefaults() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VoiceTuningStore(directory: dir)
        try Data(#"{"firstChunkCharacters": 55}"#.utf8).write(to: store.url)

        let loaded = store.load()
        #expect(loaded.workingMemoryEffort == "medium")
        #expect(loaded.workingMemoryModel == nil)
        #expect(loaded.firstChunkCharacters == 55)
    }

    @Test("changing the authoring route keeps the working memory settings")
    func routeChangeKeepsThem() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40,
                                           workingMemoryEffort: "low",
                                           workingMemoryModel: "m")
        let moved = settings.changingAuthoringRoute(to: .chatGPTAccount)
        #expect(moved.workingMemoryEffort == "low")
        #expect(moved.workingMemoryModel == "m")
    }
}
