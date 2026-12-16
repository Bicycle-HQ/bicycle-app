import Base
import Foundation
import SmartTurnKit

extension VoiceCheck {

    static func runLive(arguments: [String]) async throws {
        let config = try LiveConfig.parse(arguments)

        if case let .file(url) = config.source,
           !FileManager.default.fileExists(atPath: url.path) {
            throw LiveError.fileNotFound(url)
        }

        print(config.banner())
        print("")

        let dashboard = LiveDashboard(config: config, lanes: config.model.lanes)

        let smartTurn: SmartTurnDetectorRuntime?
        if let model = config.smartTurnModel {
            smartTurn = try SmartTurnRuntimeFactory.make(modelPath: model)
        } else {
            smartTurn = nil
        }

        // Resolved before any model loads, so a missing credential fails in seconds.
        let llm = try config.llmSessionID.map { try LiveLLMSetup.resolve(sessionID: $0) }

        var lanes: [LiveLane] = []
        for model in config.model.lanes {
            lanes.append(try await LiveLane.build(
                model: model, config: config, dashboard: dashboard,
                smartTurn: smartTurn, llm: llm))
        }

        switch config.source {
        case let .file(url):
            try await feedFile(url, config: config, lanes: lanes, dashboard: dashboard)
        case .microphone:
            try await feedMicrophone(config: config, lanes: lanes, dashboard: dashboard)
        }

        for lane in lanes { await lane.pipeline.stop() }
        await dashboard.summary()
    }

    // MARK: - Sources

    /// Paced by the wall clock like a microphone; an ASR fed a whole clip at once has different latency.
    private static func feedFile(
        _ url: URL, config: LiveConfig, lanes: [LiveLane], dashboard: LiveDashboard
    ) async throws {
        let samples = try WavReader.samples(of: url)
        let chunkSamples = config.chunkSamples
        let tailChunks = max(0, config.tailSilenceMilliseconds / config.chunkMilliseconds)
        let audioChunks = (samples.count + chunkSamples - 1) / chunkSamples

        await dashboard.note(String(
            format: "feeding %.2fs of audio as %d chunks + %d chunks of tail silence",
            Double(samples.count) / 16_000, audioChunks, tailChunks))

        let started = Date()
        var index = 0
        while index < audioChunks + tailChunks {
            let deadline = started.addingTimeInterval(Double(index) * config.chunkDuration)
            let wait = deadline.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }

            let chunk: [Float]
            if index < audioChunks {
                let start = index * chunkSamples
                let end = min(start + chunkSamples, samples.count)
                var slice = Array(samples[start..<end])
                // Pad with silence: `VadManager` pads a short chunk with its last sample, a DC step the VAD reads as energy.
                if slice.count < chunkSamples {
                    slice.append(contentsOf: [Float](repeating: 0, count: chunkSamples - slice.count))
                }
                chunk = slice
            } else {
                chunk = [Float](repeating: 0, count: chunkSamples)
            }

            let audio = CapturedAudio(samples: chunk, sampleRate: 16_000)
            for lane in lanes { await lane.pipeline.push(AudioFrame(audio: audio)) }
            index += 1
        }

        // Let in-flight decodes land before stopping.
        await dashboard.note("audio exhausted — settling for 3s so in-flight decodes can land")
        try? await Task.sleep(nanoseconds: 3_000_000_000)
    }

    private static func feedMicrophone(
        config: LiveConfig, lanes: [LiveLane], dashboard: LiveDashboard
    ) async throws {
        try await LiveMicrophone.ensurePermission()
        let microphone = LiveMicrophone(chunkSamples: config.chunkSamples)
        await dashboard.note("microphone: \(microphone.inputDescription())")

        let (stream, continuation) = AsyncStream.makeStream(
            of: CapturedAudio.self, bufferingPolicy: .bufferingNewest(64))

        // ctrl-C must reach the summary, not kill the process.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { continuation.finish() }
        interrupt.resume()

        try microphone.start { chunk in continuation.yield(chunk) }
        await dashboard.note("listening — speak, then stop. ctrl-C ends the run and prints the summary.")

        var lastLevelReport = Date()
        var reportedFirstBuffer = false
        for await chunk in stream {
            if !reportedFirstBuffer, let report = microphone.firstBuffer() {
                reportedFirstBuffer = true
                await dashboard.note("first tap buffer: \(report)")
            }
            for lane in lanes { await lane.pipeline.push(AudioFrame(audio: chunk)) }
            if Date().timeIntervalSince(lastLevelReport) >= 5 {
                lastLevelReport = Date()
                let levels = microphone.drainLevels()
                await dashboard.note(String(
                    format: "mic level (5s peak): raw %.4f → converted %.4f%@",
                    levels.raw, levels.converted,
                    levels.raw > 0.001 && levels.converted <= 0.0001
                        ? "   ← CONVERSION IS DROPPING THE AUDIO" : ""))
            }
        }

        microphone.stop()
        interrupt.cancel()
        await dashboard.note("microphone stopped — settling for 2s")
        try? await Task.sleep(nanoseconds: 2_000_000_000)
    }
}
