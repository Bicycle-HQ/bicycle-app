import Base
import Foundation
import Runtime
import SettingsKit
import Stage

/// Replaces the skill's Python scripts, so the skill needs neither python3 nor ffmpeg.
enum Subcommand {
    static let names: Set<String> = ["detect", "scenes", "lint"]

    static let usage = """
    usage: CanvasVoiceNarrator detect
           CanvasVoiceNarrator scenes --script script.json --out <dir> [--engine pocket|saral|system]
           CanvasVoiceNarrator lint --script script.json [--wpm N]
           CanvasVoiceNarrator --input narration.txt --audio audio.wav --timestamps words.json [--engine ...]

    """

    /// 0 done, 1 failed (or a blocking lint failure), 2 blocked route or bad usage.
    static func run(_ name: String, arguments: [String]) async -> Int32 {
        guard let flags = parse(arguments) else { return fail(usage, status: 2) }
        do {
            switch name {
            case "detect":
                let settings = try SettingsService.standard().settings
                print(VoiceRoute.detect(settings: settings).json(narrator: narratorPath).printed())
                return 0
            case "lint":
                guard let path = flags["--script"] else { return fail(usage, status: 2) }
                let wpm: Double?
                if let raw = flags["--wpm"] {
                    guard let value = Double(raw), value > 0 else { return fail(usage, status: 2) }
                    wpm = value
                } else {
                    wpm = nil
                }
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                guard let script = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw NarratorError.badScript("\(path) is not a JSON object")
                }
                let report = try ScriptLint.run(script: script, wpmOverride: wpm)
                print(report.json.printed())
                return report.blockingFailure ? 1 : 0
            case "scenes":
                guard let script = flags["--script"], let out = flags["--out"] else { return fail(usage, status: 2) }
                var override: TTSEngineChoice?
                if let raw = flags["--engine"] {
                    guard let engine = TTSEngineChoice(rawValue: raw) else { return fail(usage, status: 2) }
                    override = engine
                }
                return try await scenes(script: script, out: out, override: override)
            default:
                return fail(usage, status: 2)
            }
        } catch {
            return fail("CanvasVoiceNarrator \(name): \(error.localizedDescription)\n", status: 1)
        }
    }

    private static func scenes(script: String, out: String, override: TTSEngineChoice?) async throws -> Int32 {
        let settings = try SettingsService.standard().settings
        let route = VoiceRoute.detect(settings: settings, override: override)
        if route.kind == .blocked {
            print(route.json(narrator: narratorPath).printed())
            return 2
        }
        if route.engine == .bicycle {
            // No refresh hooks: a refused token fails the run.
            BicycleAuthorization.setToken(route.token)
        }
        let plan = NarrationRendererFactory.plan(
            engine: route.engine, storedVoice: route.voice,
            pocket: { PocketNarrationRenderer(placement: settings.ttsPlacement) },
            transport: URLSessionHTTPClient()
        )
        let summary = try await SceneNarration.run(
            scriptURL: URL(fileURLWithPath: script), out: URL(fileURLWithPath: out, isDirectory: true),
            route: route, narrator: narratorPath, renderer: plan.renderer, voice: plan.voice
        )
        print(summary.printed())
        return 0
    }

    /// Nil when a flag is missing its value.
    private static func parse(_ arguments: [String]) -> [String: String]? {
        var flags: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let flag = arguments[index]
            guard flag.hasPrefix("--"), index + 1 < arguments.count else { return nil }
            flags[flag] = arguments[index + 1]
            index += 2
        }
        return flags
    }

    static var narratorPath: String {
        Bundle.main.executablePath
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    }

    private static func fail(_ message: String, status: Int32) -> Int32 {
        FileHandle.standardError.write(Data(message.utf8))
        return status
    }
}
