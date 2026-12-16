import Foundation
import Testing
@testable import SettingsKit

/// The settings store: one row per setting, so a write cannot erase a key it never named.
struct SettingsStoreTests {

    static func store() throws -> SettingsStore { try SettingsStore.inMemory() }

    // MARK: - The rule the whole design exists for

    /// A pane that does not know a key cannot write over it.
    @Test("a write touches one row and leaves every sibling alone")
    func writeLeavesSiblingsAlone() throws {
        let store = try Self.store()
        try store.set(.voiceLLM, "model", "mercury-2.5")
        try store.set(.voiceLLM, "baseURL", "https://api.autoloops.ai/v1")
        try store.set(.authoringLLM, "model", "claude-sonnet-5")

        // A pane saving something else entirely.
        try store.set(.agent, "permissionMode", "auto")

        #expect(try store.string(.voiceLLM, "model") == "mercury-2.5")
        #expect(try store.string(.voiceLLM, "baseURL") == "https://api.autoloops.ai/v1")
        #expect(try store.string(.authoringLLM, "model") == "claude-sonnet-5")
    }

    /// Two domains may hold the same key name; the primary key is the pair.
    @Test("the same key in two domains is two rows")
    func sameKeyInTwoDomains() throws {
        let store = try Self.store()
        try store.set(.voiceLLM, "model", "gemma-4-26b-a4b-it")
        try store.set(.authoringLLM, "model", "mercury-2.5")

        #expect(try store.string(.voiceLLM, "model") == "gemma-4-26b-a4b-it")
        #expect(try store.string(.authoringLLM, "model") == "mercury-2.5")
    }

    @Test("writing the same key twice replaces rather than duplicates")
    func writingTwiceReplaces() throws {
        let store = try Self.store()
        try store.set(.voiceLLM, "model", "first")
        try store.set(.voiceLLM, "model", "second")

        #expect(try store.string(.voiceLLM, "model") == "second")
        #expect(try store.all(.voiceLLM).count == 1)
    }

    // MARK: - Reading what is not there

    /// An unset key reads nil, not a throw.
    @Test("an unset key reads as nil, not as an error")
    func unsetKeyIsNil() throws {
        let store = try Self.store()
        #expect(try store.string(.voiceLLM, "model") == nil)
        #expect(try store.all(.tts).isEmpty)
    }

    /// A key from a newer build loses that key and nothing else.
    @Test("a key this build does not know costs that key, never the rest")
    func unknownKeyCostsOnlyItself() throws {
        let store = try Self.store()
        try store.set(.voiceLLM, "model", "mercury-2.5")
        try store.set(.voiceLLM, "somethingFromTheFuture", "?")

        #expect(try store.string(.voiceLLM, "model") == "mercury-2.5")
        #expect(try store.all(.voiceLLM).count == 2,
                "the unknown row is kept, so a downgrade-then-upgrade does not lose it")
    }

    // MARK: - Typed accessors

    @Test("integers and booleans round-trip through the text column")
    func typedValuesRoundTrip() throws {
        let store = try Self.store()
        try store.set(.app, "firstChunkCharacters", 40)
        try store.set(.authoringLLM, "enabled", true)
        try store.set(.app, "debugMode", false)

        #expect(try store.int(.app, "firstChunkCharacters") == 40)
        #expect(try store.bool(.authoringLLM, "enabled") == true)
        #expect(try store.bool(.app, "debugMode") == false)
    }

    /// An unreadable value reads nil, not a crash and not a zero.
    @Test("a value that is not a number reads as nil rather than zero")
    func unparseableNumberIsNil() throws {
        let store = try Self.store()
        try store.set(.app, "firstChunkCharacters", "not a number")
        #expect(try store.int(.app, "firstChunkCharacters") == nil)
    }

    // MARK: - Removing

    @Test("removing a key leaves its domain's other keys in place")
    func removingOneKey() throws {
        let store = try Self.store()
        try store.set(.voiceLLM, "model", "mercury-2.5")
        try store.set(.voiceLLM, "effort", "low")
        try store.remove(.voiceLLM, "model")

        #expect(try store.string(.voiceLLM, "model") == nil)
        #expect(try store.string(.voiceLLM, "effort") == "low")
    }

    // MARK: - Durability

    @Test("values survive closing and reopening the file")
    func valuesSurviveReopen() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("settingskit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("settings.sqlite").path

        do {
            let store = try SettingsStore(path: path)
            try store.set(.voiceLLM, "model", "mercury-2.5")
        }

        let reopened = try SettingsStore(path: path)
        #expect(try reopened.string(.voiceLLM, "model") == "mercury-2.5")
    }

    /// A second migration run must be a no-op.
    @Test("reopening does not re-run the schema over existing rows")
    func migrationIsIdempotent() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("settingskit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("settings.sqlite").path

        do {
            let store = try SettingsStore(path: path)
            try store.set(.tts, "engine", "pocket")
        }
        do {
            let store = try SettingsStore(path: path)
            #expect(try store.string(.tts, "engine") == "pocket")
        }
        let third = try SettingsStore(path: path)
        #expect(try third.string(.tts, "engine") == "pocket")
    }

    // MARK: - Every domain

    /// All six, so adding a seventh without a home here is visible.
    @Test("every domain round-trips")
    func everyDomainRoundTrips() throws {
        let store = try Self.store()
        for domain in SettingsDomain.allCases {
            try store.set(domain, "probe", domain.rawValue)
        }
        for domain in SettingsDomain.allCases {
            #expect(try store.string(domain, "probe") == domain.rawValue)
        }
        #expect(SettingsDomain.allCases.count == 6,
                "six domains: the owner's five model elements, plus app for what fits none")
    }
}
