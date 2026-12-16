import Foundation
import RuntimeCore

/// One speech model a user can choose. Card prose lives here so it cannot drift from the model it describes.
public struct SpeechModel: Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let summary: String
    /// `nil` means not yet measured; never a guess.
    public let approximateBytes: Int64?
    public let languageCount: Int
    public let isDefault: Bool
    /// Per model: names differ between models (`JointDecision.mlmodelc` vs `joint_decision.mlmodelc`).
    public let requiredBundles: [String]

    public var approximateSizeDescription: String {
        guard let approximateBytes else { return "size unknown until first download" }
        return ByteCountFormatter.string(fromByteCount: approximateBytes, countStyle: .file)
    }
}

/// Exactly the variants FluidAudio's `AsrModelVersion` supports; a model the engine cannot load wastes a big download.
public enum SpeechModelCatalog {

    /// The joint bundle is per variant (`JointDecisionv3.mlmodelc` for v3, `JointDecision.mlmodelc` for v2), so it is not here.
    private static let sharedBatchBundles = [
        "Preprocessor.mlmodelc",
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
    ]

    public static let all: [SpeechModel] = [
        SpeechModel(
            id: "parakeet-v3",
            displayName: "Parakeet v3",
            summary: """
                The best default for everyday use: fast enough to feel \
                responsive, and it follows around 25 languages.
                """,
            approximateBytes: 469_000_000,
            languageCount: 25,
            isDefault: true,
            requiredBundles: sharedBatchBundles + ["JointDecisionv3.mlmodelc"]
        ),
        SpeechModel(
            id: "parakeet-v2",
            displayName: "Parakeet v2",
            summary: """
                English only, and a little smaller. Worth choosing if you \
                only ever dictate in English and want the tighter model.
                """,
            approximateBytes: 461_000_000,
            languageCount: 1,
            isDefault: false,
            requiredBundles: sharedBatchBundles + ["JointDecision.mlmodelc"]
        ),
    ]

    /// Streaming end-of-utterance model (parakeet_realtime_eou_120m, 160 ms chunks), offered via
    /// `selectable`. Its bundle names differ from the batch models'; 428 MB on disk.
    public static let streamingEou = SpeechModel(
        id: "parakeet-eou-160ms",
        displayName: "Parakeet Realtime EOU (120M, 160 ms)",
        summary: """
            Transcribes and detects end-of-utterance in one pass, lowercase \
            and unpunctuated. Reaches a first result far faster than the \
            batch models above (179 ms vs. 3,648 ms to first partial, \
            measured), with comparable accuracy.
            """,
        approximateBytes: 428_000_000,
        languageCount: 1,
        isDefault: false,
        requiredBundles: [
            "streaming_encoder.mlmodelc",
            "decoder.mlmodelc",
            "joint_decision.mlmodelc",
            "vocab.json",
        ]
    )

    public static let streamingNemotron = SpeechModel(
        id: "nemotron-multilingual-2240ms",
        displayName: "Nemotron 3.5 Streaming (0.6B)",
        summary: """
            A broader multilingual streaming recognizer for Apple Silicon. It \
            is a good choice when names, terminology, or languages make a \
            simpler English-first recognizer unreliable.
            """,
        // 649,320 KiB on disk.
        approximateBytes: 665_000_000,
        languageCount: 100,
        isDefault: false,
        requiredBundles: [
            "preprocessor.mlmodelc",
            "encoder.mlmodelc",
            "decoder.mlmodelc",
            "joint.mlmodelc",
            "decoder_joint.mlmodelc",
            "metadata.json",
            "tokenizer.json",
        ]
    )

    /// Separate from `all`, which lists only the batch variants `AsrModelVersion` supports.
    public static var selectable: [SpeechModel] { all + [streamingEou, streamingNemotron] }

    public static var `default`: SpeechModel {
        all.first(where: \.isDefault) ?? all[0]
    }

    public static func model(id: String) -> SpeechModel? {
        selectable.first { $0.id == id }
    }
}

public enum SpeechModelLocation {

    public enum Verdict: Sendable, Equatable {
        case usable
        case missingBundles([String])
        case noSuchFolder
    }

    /// Exact per-name and per-shape check: `.mlmodelc` must be a directory, anything else a file; a near miss must fail here.
    public static func validate(_ folder: URL, against model: SpeechModel) -> Verdict {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return .noSuchFolder }

        let missing = model.requiredBundles.filter { bundle in
            var bundleIsDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(
                atPath: folder.appendingPathComponent(bundle).path, isDirectory: &bundleIsDirectory
            )
            guard exists else { return true }
            let expectsDirectory = bundle.hasSuffix(".mlmodelc")
            return bundleIsDirectory.boolValue != expectsDirectory
        }
        return missing.isEmpty ? .usable : .missingBundles(missing)
    }
}

public struct SpeechModelSettings: Sendable, Equatable, Codable {
    public let selectedID: String
    public let customPath: String?

    public init(selectedID: String, customPath: String?) {
        self.selectedID = selectedID
        self.customPath = customPath
    }

    /// A saved id the catalog no longer offers falls back to the default.
    public var resolvedModel: SpeechModel {
        SpeechModelCatalog.model(id: selectedID) ?? SpeechModelCatalog.default
    }

    /// Reported, not ignored: silently re-downloading would confuse someone who pointed at their own copy.
    public var customPathProblem: SpeechModelLocation.Verdict? {
        guard let customPath else { return nil }
        let verdict = SpeechModelLocation.validate(
            URL(fileURLWithPath: customPath, isDirectory: true), against: resolvedModel
        )
        return verdict == .usable ? nil : verdict
    }
}

public struct SpeechModelSettingsStore: Sendable {

    private let directory: URL

    public init(directory: URL = SupportDirectories.supportDirectory) {
        self.directory = directory
    }

    public var url: URL { directory.appendingPathComponent("speech-model.json") }

    /// Never throws: the defaults are always a working configuration.
    public func load() -> SpeechModelSettings {
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(SpeechModelSettings.self, from: data)
        else {
            return SpeechModelSettings(selectedID: SpeechModelCatalog.default.id, customPath: nil)
        }
        return settings
    }

    public func save(_ settings: SpeechModelSettings) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try DurableFile.writeDurably(try encoder.encode(settings), to: url)
    }
}
