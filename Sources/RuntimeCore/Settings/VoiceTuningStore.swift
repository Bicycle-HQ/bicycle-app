import Base
import Foundation

/// Never throws on load: an unreadable settings file is no reason to refuse to start.
public struct VoiceTuningStore: Sendable {

    private let directory: URL

    public init(directory: URL = SupportDirectories.supportDirectory) {
        self.directory = directory
    }

    public var url: URL { directory.appendingPathComponent("voice-tuning.json") }

    /// The default matches `SpeechChunker.init`'s `firstChunkCharacters: 80`.
    public func load() -> VoiceTuningSettings {
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(VoiceTuningSettings.self, from: data)
        else {
            return VoiceTuningSettings(firstChunkCharacters: 80)
        }
        return settings
    }

    public func save(_ settings: VoiceTuningSettings) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try DurableFile.writeDurably(try encoder.encode(settings), to: url)
    }
}
