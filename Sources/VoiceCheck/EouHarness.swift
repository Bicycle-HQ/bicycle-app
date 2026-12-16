import AVFoundation
import Base
import Perceive
import FluidAudio
import Foundation

// MARK: - Fixture manifest

struct Script: Decodable {
    /// Fixtures are synthesised with macOS `say`, not recorded.
    struct Generation: Decodable {
        let method: String
        let note: String
    }

    struct Clip: Decodable {
        let id: String
        let file: String
        let text: String
        let language: String
        let voice: String
        let expectedTurnEnds: Int
        /// Milliseconds from clip start to the end of the last speech segment; trailing pad is not speech.
        let speechEndMs: Int
        let note: String

        func url(in fixtures: URL) -> URL {
            fixtures.appendingPathComponent(file)
        }
    }

    let generation: Generation
    let clips: [Clip]

    static func load(_ fixtures: URL) throws -> Script {
        let data = try Data(contentsOf: fixtures.appendingPathComponent("script.json"))
        return try JSONDecoder().decode(Script.self, from: data)
    }
}

// MARK: - WAV reading

enum WavReader {
    enum ReaderError: Error, CustomStringConvertible {
        case empty(URL)
        case unexpectedFormat(URL, sampleRate: Double, channels: UInt32)

        var description: String {
            switch self {
            case let .empty(url):
                return "no samples read from \(url.lastPathComponent)"
            case let .unexpectedFormat(url, sampleRate, channels):
                return "\(url.lastPathComponent) is \(sampleRate) Hz / \(channels) ch — "
                    + "fixtures must be 16000 Hz mono"
            }
        }
    }

    /// Fails on a format mismatch rather than resampling, so a wrong fixture cannot skew timings silently.
    static func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1 else {
            throw ReaderError.unexpectedFormat(url, sampleRate: format.sampleRate, channels: format.channelCount)
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ReaderError.empty(url)
        }
        try file.read(into: buffer)
        guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else {
            throw ReaderError.empty(url)
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    static func slices(of url: URL, milliseconds: Int) throws -> [CapturedAudio] {
        let all = try samples(of: url)
        guard !all.isEmpty else { return [] }
        let sliceSize = max(1, Int(16_000.0 * Double(milliseconds) / 1000.0))
        var result: [CapturedAudio] = []
        var start = 0
        while start < all.count {
            let end = min(start + sliceSize, all.count)
            result.append(CapturedAudio(samples: Array(all[start..<end]), sampleRate: 16_000))
            start = end
        }
        return result
    }
}

// MARK: - Tier 2/3 stand-ins

/// Passes through the Silero classification already made in `runEouTier23`.
struct PassthroughSilenceGate: SilenceProposing {
    func isSilent(_ trailing: TrailingAudio) -> Bool {
        if case .silence = trailing { return true }
        return false
    }
}

/// Stands in for `CanvasMac.SmartTurnDetector`, which this target cannot reach; always abstains, so `--tier 2` degrades to tier 3.
struct AbstainingSmartTurn: TurnConfirming {
    func speakerHasFinished(_ audio: CapturedAudio) async -> Bool? { nil }
}

// MARK: - Driving the tiers

extension StreamingEouAsrManager {
    func set(eouDebounceMs value: Int) {
        eouDebounceMs = value
    }
}

extension VoiceCheck {
    /// Fixtures fed with no sleeping: this measures the detector, not the wall clock.
    static func runEou(tier: Int, fixtures: URL, sweep: [Int]) async throws {
        let script = try Script.load(fixtures)
        print("VoiceCheck eou — tier \(tier), \(script.clips.count) fixtures, sweep \(sweep)\n")
        print(
            "Note: falseEnds is near-vestigial in this table. The driver stops feeding a clip "
                + "at its FIRST confirmed end, so an over-eager detector can never post more ends "
                + "than expected — it shows up as an EARLY end instead. Read earlyEnds as the "
                + "column that actually discriminates a detector that fires too soon.\n")

        switch tier {
        case 1:
            try await runEouTier1(script: script, fixtures: fixtures, sweep: sweep)
        case 2, 3:
            try await runEouTier23(script: script, fixtures: fixtures, tier: tier, sweep: sweep)
        default:
            print("FAIL — --tier must be 1, 2, or 3 (got \(tier))")
            exit(1)
        }
    }

    /// One model load for the whole sweep; latency is read from audio consumed (`getEouTimestampsMs()`), not wall clock.
    static func runEouTier1(script: Script, fixtures: URL, sweep: [Int]) async throws {
        let manager = StreamingEouAsrManager(chunkSize: .ms160, eouDebounceMs: sweep.first ?? 1_280)

        // Not `manager.loadModels()`: it appends `folderName` twice. This mirrors `downloadStreamingEou()` so the app's copy is used.
        let modelsRoot = MLModelConfigurationUtils.defaultModelsDirectory()
        try await ModelHub.download(.parakeetEou160, to: modelsRoot)
        let modelDir = modelsRoot.appendingPathComponent(Repo.parakeetEou160.folderName, isDirectory: true)
        try await manager.loadModels(from: modelDir)

        // `falseEnds` is structurally 0 for tier 1 (one EOU per session); `earlyEnds` is the discriminating column.
        print("debounceMs  falseEnds  missedEnds  earlyEnds  medianDetectLatencyMs")
        for debounce in sweep {
            await manager.reset()
            await manager.set(eouDebounceMs: debounce)

            var clipResults: [TurnDetectionScorer.ClipResult] = []
            for clip in script.clips {
                let url = clip.url(in: fixtures)
                // Stop at the first confirmed end, as tiers 2/3 do.
                for slice in try WavReader.slices(of: url, milliseconds: 160) {
                    guard let buffer = pcmBuffer(for: slice) else { continue }
                    _ = try await manager.process(audioBuffer: buffer)
                    if await manager.eouDetected { break }
                }
                let latencies = await manager.getEouTimestampsMs()
                clipResults.append(
                    TurnDetectionScorer.ClipResult(
                        expectedTurnEnds: clip.expectedTurnEnds, speechEndMs: clip.speechEndMs,
                        observedLatenciesMs: latencies))
                await manager.reset()
            }

            let summary = TurnDetectionScorer.score(clipResults)
            print(String(
                format: "%10d %10d %11d %10d %@",
                debounce, summary.falseEnds, summary.missedEnds, summary.earlyEnds,
                medianColumn(summary.medianLatencyMs, width: 22)))
        }
    }

    /// Feeding stops at the first confirmed end; re-arming inside a pause made `falseEnds` scale with 1/`candidateSilence`.
    static func runEouTier23(script: Script, fixtures: URL, tier: Int, sweep: [Int]) async throws {
        guard let detectorTier = TurnDetectionTier(rawValue: tier) else {
            print("FAIL — unsupported tier \(tier)")
            exit(1)
        }

        print("loading VAD…")
        let vad = try await VadManager()
        let chunkMs = Int((Double(VadManager.chunkSize) / Double(VadManager.sampleRate) * 1_000).rounded())

        print("onset gate: \(SpeechOnsetGate().requiredRunChunks) consecutive above-threshold "
              + "chunk(s) (~\(SpeechOnsetGate().requiredRunChunks * chunkMs)ms) before a turn may open")
        print("candidateSilenceMs  falseEnds  missedEnds  earlyEnds  medianDetectLatencyMs")
        for candidateMs in sweep {
            let tuning = TurnDetectionTuning(candidateSilence: Double(candidateMs) / 1_000)
            var clipResults: [TurnDetectionScorer.ClipResult] = []

            for clip in script.clips {
                let url = clip.url(in: fixtures)
                let samples = try WavReader.samples(of: url)
                let vadResults = try await vad.process(samples)

                let confirmer: TurnConfirming? = detectorTier == .two ? AbstainingSmartTurn() : nil
                let detector = TieredTurnDetector(
                    vad: PassthroughSilenceGate(), confirmer: confirmer, tier: detectorTier, tuning: tuning)

                var elapsedMs = 0
                var silenceMs: TimeInterval = 0
                var latencies: [Int] = []
                // The same onset gate the live loop runs, so a gate that drops a fixture shows as `missedEnds`.
                var onsetGate = SpeechOnsetGate()
                for result in vadResults {
                    elapsedMs += chunkMs
                    guard onsetGate.admit(isAboveThreshold: result.isVoiceActive) else { continue }
                    if result.isVoiceActive {
                        silenceMs = 0
                        _ = await detector.candidateReached(trailing: .speech)
                    } else {
                        silenceMs += Double(chunkMs) / 1_000
                        if await detector.candidateReached(trailing: .silence(silenceMs)) {
                            latencies.append(elapsedMs)
                            break
                        }
                    }
                }

                clipResults.append(
                    TurnDetectionScorer.ClipResult(
                        expectedTurnEnds: clip.expectedTurnEnds, speechEndMs: clip.speechEndMs,
                        observedLatenciesMs: latencies))
            }

            let summary = TurnDetectionScorer.score(clipResults)
            print(String(
                format: "%18d %10d %11d %10d %@",
                candidateMs, summary.falseEnds, summary.missedEnds, summary.earlyEnds,
                medianColumn(summary.medianLatencyMs, width: 22)))
        }
    }

    /// `nil` prints `—`, never `0`.
    static func medianColumn(_ ms: Int?, width: Int) -> String {
        let text = ms.map(String.init) ?? "—"
        let pad = max(0, width - text.count)
        return String(repeating: " ", count: pad) + text
    }

    /// Mirrors `StreamingParakeet.pcmBuffer`, which this target cannot reach.
    static func pcmBuffer(for audio: CapturedAudio) -> AVAudioPCMBuffer? {
        guard !audio.samples.isEmpty,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: audio.sampleRate,
                channels: 1, interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(audio.samples.count)
        channel.update(from: audio.samples, count: audio.samples.count)
        return buffer
    }
}

extension VoiceCheck {
    /// Leading run of `isVoiceActive` per fixture: how long an onset debounce can be before it drops one-word answers. Run over the whole set.
    static func runOnsetProbe(fixtures: URL, clipIDs: [String]) async throws {
        let script = try Script.load(fixtures)
        print("loading VAD…")
        let vad = try await VadManager()
        let chunkMs = Int((Double(VadManager.chunkSize) / Double(VadManager.sampleRate) * 1_000).rounded())

        for clip in script.clips where clipIDs.isEmpty || clipIDs.contains(clip.id) {
            let url = clip.url(in: fixtures)
            let samples = try WavReader.samples(of: url)
            let results = try await vad.process(samples)
            let active = results.map { $0.isVoiceActive }

            var runLength = 0
            var firstRun: [Int: Int] = [:]
            for (i, isActive) in active.enumerated() {
                runLength = isActive ? runLength + 1 : 0
                for n in 1...5 where firstRun[n] == nil && runLength >= n {
                    firstRun[n] = i
                }
            }

            print("\n\(clip.id) (\"\(clip.text)\", speechEndMs=\(clip.speechEndMs)):")
            print("  active per \(chunkMs)ms chunk: " + active.map { $0 ? "1" : "0" }.joined())
            for n in 1...4 {
                if let idx = firstRun[n] {
                    let elapsedMs = (idx + 1) * chunkMs
                    print("  run>=\(n) chunks: confirmed at chunk index \(idx) (~\(elapsedMs)ms elapsed)")
                } else {
                    print("  run>=\(n) chunks: never reached in this clip")
                }
            }
        }
    }
}

// MARK: - Barge-in probe (Task C3)

/// What the streaming ASR emits at clip start: barge-in reads words, not energy, since a cough has energy but no words.
extension VoiceCheck {

    /// Locked: `setPartialCallback` delivers from FluidAudio's own isolation domain.
    final class PartialLog: @unchecked Sendable {
        struct Event: Sendable { let audioMs: Int; let text: String }
        private let lock = NSLock()
        private var audioMs = 0
        private var events: [Event] = []

        func mark(audioMs value: Int) {
            lock.lock(); audioMs = value; lock.unlock()
        }
        func record(_ text: String) {
            lock.lock(); events.append(Event(audioMs: audioMs, text: text)); lock.unlock()
        }
        func drain() -> [Event] {
            lock.lock(); defer { events = []; lock.unlock() }
            return events
        }
    }

    static func runBargeInProbe(fixtures: URL, clipIDs: [String]) async throws {
        let script = try Script.load(fixtures)
        let sliceMs = 160
        print("loading streaming ASR…")
        let manager = StreamingEouAsrManager(chunkSize: .ms160, eouDebounceMs: 1_280)
        // Same directory resolution as `runEouTier1`.
        let modelsRoot = MLModelConfigurationUtils.defaultModelsDirectory()
        try await ModelHub.download(.parakeetEou160, to: modelsRoot)
        let modelDir = modelsRoot.appendingPathComponent(Repo.parakeetEou160.folderName, isDirectory: true)
        try await manager.loadModels(from: modelDir)

        let log = PartialLog()
        await manager.setPartialCallback { text in log.record(text) }
        // The EOU callback is logged too: short fixtures may produce text there and no partial.
        let eouLog = PartialLog()
        await manager.setEouCallback { text in eouLog.record(text) }

        print("\nclip                        firstPartialMs  chars  words  text")
        var rows: [(String, Int?, Int, Int, String)] = []

        for clip in script.clips where clipIDs.isEmpty || clipIDs.contains(clip.id) {
            await manager.reset()
            _ = log.drain()
            _ = eouLog.drain()
            let slices = try WavReader.slices(of: clip.url(in: fixtures), milliseconds: sliceMs)
            for (i, slice) in slices.enumerated() {
                log.mark(audioMs: (i + 1) * sliceMs)
                eouLog.mark(audioMs: (i + 1) * sliceMs)
                guard let buffer = pcmBuffer(for: slice) else { continue }
                _ = try await manager.process(audioBuffer: buffer)
                if await manager.eouDetected { break }
            }
            let events = log.drain()
            let eouEvents = eouLog.drain()
            // The manager emits empty strings before it has decoded anything.
            let worded = events.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

            print("\n\(clip.id) — \"\(clip.text)\" (speechEndMs=\(clip.speechEndMs))")
            for event in eouEvents.prefix(3) {
                print(String(format: "  EOU %6dms  \"%@\"", event.audioMs,
                             event.text.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            if worded.isEmpty {
                print("  NO worded partial in the whole clip")
                rows.append((clip.id, nil, 0, 0, ""))
            } else {
                for event in worded.prefix(6) {
                    let trimmed = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    print(String(format: "  %6dms  chars=%-3d words=%-2d  \"%@\"",
                                 event.audioMs, trimmed.count, wordCount(trimmed), trimmed))
                }
                let first = worded[0]
                let firstText = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
                rows.append((clip.id, first.audioMs, firstText.count, wordCount(firstText), firstText))
            }
        }

        print("\n=== first worded partial per clip ===")
        print("clip                     firstMs  chars  words  text")
        for row in rows {
            print(String(format: "%-24@ %7@ %6d %6d  \"%@\"",
                         row.0 as NSString,
                         (row.1.map { "\($0)" } ?? "—") as NSString,
                         row.2, row.3, row.4))
        }
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count
    }
}
