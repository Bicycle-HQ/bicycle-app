import Base
import FluidAudio
import Foundation

/// Writes the voice-picker samples; the picker never synthesises one.
enum PocketVoiceSamples {
    static func run(directory: String) async throws {
        let out = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let manager = PocketTtsManager()
        try await manager.initialize()
        for voice in PocketTTSVoice.all {
            let audio = try await manager.synthesize(text: PocketTTSVoice.samplePhrase, voice: voice.id)
            let file = out.appendingPathComponent("\(voice.id).wav")
            try audio.write(to: file)
            print("\(voice.id) \(audio.count) bytes")
        }
    }
}
