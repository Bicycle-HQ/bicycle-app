import AVFoundation
import Stage
import FluidAudio
import Foundation
import Base
import Runtime
import SettingsKit

/// Engine choice lives in CanvasCore's `NarrationRendererFactory`; this target supplies PocketTTS, which needs FluidAudio.
@main
struct CanvasVoiceNarrator {
    private struct Options {
        let input: URL
        let audio: URL
        let timestamps: URL
        /// Overrides the saved setting, for running by hand against another engine.
        let engine: TTSEngineChoice?

        init(arguments: [String]) throws {
            var values: [String: String] = [:]
            var index = 0
            while index < arguments.count {
                let flag = arguments[index]
                guard ["--input", "--audio", "--timestamps", "--engine"].contains(flag),
                      index + 1 < arguments.count else { throw NarrationError.usage }
                values[flag] = arguments[index + 1]
                index += 2
            }
            guard let input = values["--input"], let audio = values["--audio"],
                  let timestamps = values["--timestamps"] else { throw NarrationError.usage }
            self.input = URL(fileURLWithPath: input)
            self.audio = URL(fileURLWithPath: audio)
            self.timestamps = URL(fileURLWithPath: timestamps)
            if let raw = values["--engine"] {
                guard let engine = TTSEngineChoice(rawValue: raw) else { throw NarrationError.usage }
                self.engine = engine
            } else {
                self.engine = nil
            }
        }
    }

    private enum NarrationError: LocalizedError {
        case usage
        case emptyNarration

        var errorDescription: String? {
            switch self {
            case .usage:
                return "Usage: CanvasVoiceNarrator --input narration.txt --audio audio.mp3 "
                    + "--timestamps word-timestamps.json [--engine system|pocket|saral]"
            case .emptyNarration:
                return "Video narration is empty."
            }
        }
    }

    static func main() async {
        // First: `Trace` drops lines until a tracer is installed.
        Trace.install(StderrTracer())
        let arguments = Array(CommandLine.arguments.dropFirst())
        // The flag form below is video-gen's stage 3 and must stay as it is.
        if let first = arguments.first, Subcommand.names.contains(first) {
            Foundation.exit(await Subcommand.run(first, arguments: Array(arguments.dropFirst())))
        }
        do {
            let options = try Options(arguments: arguments)
            let tuning = try SettingsService.standard().settings
            let narration = try String(contentsOf: options.input, encoding: .utf8)
            guard !narration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NarrationError.emptyNarration
            }
            let plan = NarrationRendererFactory.plan(
                engine: options.engine ?? tuning.ttsEngine,
                storedVoice: tuning.ttsVoice,
                pocket: { PocketNarrationRenderer(placement: tuning.ttsPlacement) },
                transport: URLSessionHTTPClient()
            )
            let rendered = try await plan.renderer.render(
                text: NarrationScript.spokenText(in: narration), voice: plan.voice
            )
            try FileManager.default.createDirectory(
                at: options.audio.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try rendered.audio.write(to: options.audio, options: .atomic)
            let timestamps = NarrationScript.TimestampFile(
                audioDuration: rendered.duration, provider: plan.renderer.provider, voiceID: plan.voice,
                words: NarrationScript.timedWords(
                    in: narration, duration: rendered.duration, wordTimings: rendered.wordTimings
                )
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(timestamps).write(to: options.timestamps, options: .atomic)
            print("Canvas narration ready: provider=\(plan.renderer.provider) voice=\(plan.voice) "
                + "duration=\(rendered.duration)")
        } catch {
            FileHandle.standardError.write(Data("CanvasVoiceNarrator: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }
}

/// Loads on the first render and is reused, so `scenes` pays the load once.
struct PocketNarrationRenderer: NarrationRendering {
    let provider = "canvas-pocket-tts"
    let placement: TTSPlacementChoice
    private let loaded = LoadedManager()

    init(placement: TTSPlacementChoice) {
        self.placement = placement
    }

    func render(text: String, voice: String) async throws -> RenderedNarration {
        let manager = try await loaded.manager(voice: voice, placement: fluidPlacement)
        let audio = try await manager.synthesize(text: text, voice: voice)
        let duration = try AVAudioPlayer(data: audio).duration
        return RenderedNarration(audio: audio, duration: duration, wordTimings: nil)
    }

    private var fluidPlacement: PocketTtsModelPlacement {
        switch placement {
        case .gpu: return .gpu
        case .neuralEngine: return .ane
        case .neuralEngineResident: return .aneState
        }
    }
}

private actor LoadedManager {
    private var manager: PocketTtsManager?

    func manager(voice: String, placement: PocketTtsModelPlacement) async throws -> PocketTtsManager {
        if let manager { return manager }
        let fresh = PocketTtsManager(defaultVoice: voice, placement: placement)
        try await fresh.initialize()
        manager = fresh
        return fresh
    }
}
