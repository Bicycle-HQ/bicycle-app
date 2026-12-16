import Foundation

/// Where FluidAudio keeps PocketTTS English and which files must exist. Shared by settings and the narrator so they agree.
public enum PocketTTSModelFiles {
    public static func directory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".cache/fluidaudio/Models/pocket-tts/v2.1/english")
    }

    public static let requiredBundles = [
        "cond_prefill_ane.mlmodelc",
        "flowlm_step_ane.mlmodelc",
        "flow_decoder_fused.mlmodelc",
        "mimi_decoder.mlmodelc",
        "constants_bin",
    ]

    public static func isComplete(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let folder = directory(home: home)
        return requiredBundles.allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
}
