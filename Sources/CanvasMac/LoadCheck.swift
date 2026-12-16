import Runtime
import Perceive
import Foundation

/// `swift run CanvasMac loadcheck [--serial] --runs 3`: Talk-press model load time, concurrent vs serial (three CoreML loads may contend).
/// Each run builds fresh adapters; OS and CoreML caches stay warm on purpose, as for a repeat Talk press.
enum LoadCheck {

    static func run(arguments: [String]) async -> Int32 {
        var serial = false
        var runs = 3

        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--serial":
                serial = true
            case "--runs":
                index += 1
                guard index < arguments.count, let value = Int(arguments[index]), value > 0 else {
                    print("FAIL — --runs needs a positive number")
                    return 1
                }
                runs = value
            case "--help", "-h":
                print("usage: CanvasMac loadcheck [--serial] [--runs N]")
                return 0
            default:
                print("FAIL — unknown flag \(arguments[index])")
                return 1
            }
            index += 1
        }

        let settings = AppSettings.current
        let asrChoice = VoicePipelineFactory.ASRChoice.fromSettings(settings)
        let recogniserSpec = RecogniserSpec.resolve(
            tuning: settings,
            nemotronCustomDirectory: VoicePipelineFactory.nemotronCustomDirectory())
        let asrLabel: String
        switch asrChoice {
        case .englishOnlyFast: asrLabel = "Parakeet EOU 120M"
        case .multilingual: asrLabel = "Parakeet 0.6B"
        case .nemotronMultilingual:
            asrLabel = "Nemotron 3.5 Streaming 0.6B (\(settings.nemotronChunkSize.displayName))"
        case .bicycleCloud: asrLabel = "Bicycle Cloud"
        }

        print("Canvas model load check — \(serial ? "one after another" : "all three at once")")
        print("  turn detection  \(settings.smartTurnEnabled ? "Smart Turn v3 over Silero" : "Silero alone")")
        print("  recogniser      \(asrLabel)")
        print("  synthesis       \(settings.ttsEngine == .pocket ? "PocketTTS" : "system voice (loads nothing)")")
        print("  runs            \(runs)")
        print("")

        let smartTurnModel: URL?
        if settings.smartTurnEnabled {
            switch BundledSmartTurnModel.locate() {
            case let .found(url):
                smartTurnModel = url
            case let .missing(searched):
                print("FAIL — \(BundledSmartTurnModelMissing(searched: searched).localizedDescription)")
                return 1
            }
        } else {
            smartTurnModel = nil
        }

        var totals: [Double] = []
        for run in 1...runs {
            let transcriber = VoicePipelineFactory.makeTranscriber(recogniserSpec)
            let engine = settings.ttsEngine
            let player = FallbackUtterancePlayer(
                system: SystemUtterancePlayer(),
                pocket: PocketTtsUtterancePlayer(),
                engine: { engine })

            let timings = Timings()
            let turnDetector: @Sendable () async throws -> Void = {
                let started = ContinuousClock.now
                _ = try await LoadedDetector.load(smartTurnModel: smartTurnModel)
                await timings.record("turn detector", since: started)
            }
            let recogniser: @Sendable () async throws -> Void = {
                let started = ContinuousClock.now
                try await transcriber.prepare()
                await timings.record(asrLabel, since: started)
            }
            let synthesis: @Sendable () async throws -> Void = {
                guard engine == .pocket else { return }
                let started = ContinuousClock.now
                try await player.prepareForConversation()
                await timings.record("PocketTTS", since: started)
            }

            let wallClockStart = ContinuousClock.now
            do {
                if serial {
                    try await turnDetector()
                    try await recogniser()
                    try await synthesis()
                } else {
                    try await ParallelModelLoad.load(
                        turnDetector: turnDetector, recogniser: recogniser, synthesis: synthesis)
                }
            } catch {
                print("FAIL — run \(run) — \(error.localizedDescription)")
                return 1
            }
            let total = seconds(since: wallClockStart)
            totals.append(total)

            let parts = await timings.lines
            print(String(format: "  run %d  %.1fs total   %@", run, total, parts.joined(separator: "   ")))
        }

        print("")
        let best = totals.min() ?? 0
        let worst = totals.max() ?? 0
        let mean = totals.reduce(0, +) / Double(totals.count)
        print(String(format: "  %@: mean %.1fs over %d runs (best %.1fs, worst %.1fs)",
                     serial ? "one after another" : "all three at once", mean, totals.count, best, worst))
        return 0
    }

    /// An actor: concurrent loads record from three tasks.
    private actor Timings {
        private var recorded: [String] = []
        var lines: [String] { recorded }

        func record(_ name: String, since started: ContinuousClock.Instant) {
            recorded.append(String(format: "%@ %.1fs", name, LoadCheck.seconds(since: started)))
        }
    }

    private enum LoadedDetector {
        static func load(smartTurnModel: URL?) async throws -> any VoiceActivityClassifying {
            guard let smartTurnModel else { return try await LiveSileroVAD.load() }
            return try await SmartTurnVoiceActivity.load(modelPath: smartTurnModel)
        }
    }

    fileprivate static func seconds(since started: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - started
        return Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
    }
}
