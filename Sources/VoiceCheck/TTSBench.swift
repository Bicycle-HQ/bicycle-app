import AVFoundation
import Base
import Stage
import FluidAudio
import Foundation

// System voice vs PocketTTS on one chunked reply, driving the libraries directly because `CanvasMac` cannot be imported.
extension VoiceCheck {

    /// Multi-sentence, so chunking yields several chunks and gaps are measurable.
    static let benchReply = """
        I found the bug — it was a race condition in the queue's drain loop. \
        The fix removes the early return and adds a completion signal instead. \
        I ran the full test suite and all five hundred and seventeen tests pass. \
        Let me know if you want me to open a pull request.
        """

    static func runTTSBench(arm: String = "all") async throws {
        // Chunk-policy arms replay their own reply with recorded timing; see `ChunkPolicyBench.swift`.
        if arm.hasPrefix("chunkpolicy-") {
            await runChunkPolicyBench(policy: String(arm.dropFirst("chunkpolicy-".count)))
            return
        }

        var chunker = SpeechChunker()
        var chunks = chunker.accept(benchReply)
        if let tail = chunker.flush() { chunks.append(tail) }

        print("VoiceCheck ttsbench — PocketTTS usability measurement (arm: \(arm))\n")
        print("reply: \"\(benchReply)\"")
        print("chunked into \(chunks.count) pieces by SpeechChunker (default firstChunkCharacters: 80):")
        for (i, chunk) in chunks.enumerated() {
            print(String(format: "  [%d] %3d chars, midSentence=%@ — \"%@\"",
                         i, chunk.text.count, String(chunk.isMidSentence), chunk.text))
        }
        print("")

        // One PocketTTS arm per process; see `VoiceCheckMain`.
        switch arm {
        case "system":
            _ = await benchSystemVoice(chunks: chunks)
            return
        case "buffered":
            _ = await benchPocketTTS(chunks: chunks, warmUp: false)
            return
        case "buffered-warm":
            _ = await benchPocketTTS(chunks: chunks, warmUp: true)
            return
        case "session":
            _ = await benchPocketSession(chunks: chunks)
            return
        default:
            break
        }

        let systemResult = await benchSystemVoice(chunks: chunks)
        print("")
        let pocketResult = await benchPocketTTS(chunks: chunks, warmUp: false)

        print("\n==================== summary ====================")
        printSummaryRow(label: "engine", system: "system", pocket: "pocket")
        printSummaryRow(
            label: "time to first audio",
            system: String(format: "%.0f ms", systemResult.firstAudio * 1000),
            pocket: String(format: "%.0f ms", pocketResult.firstAudio * 1000)
        )
        printSummaryRow(
            label: "cold model load",
            system: "n/a (no model)",
            pocket: String(format: "%.2f s", pocketResult.loadSeconds)
        )
        printSummaryRow(
            label: "resident memory added",
            system: String(format: "%.0f MB", systemResult.memoryDeltaMB),
            pocket: String(format: "%.0f MB", pocketResult.memoryDeltaMB)
        )
        let systemGap = systemResult.gaps.max() ?? 0
        let pocketGap = pocketResult.gaps.max() ?? 0
        printSummaryRow(
            label: "worst inter-chunk gap",
            system: String(format: "%.0f ms", systemGap * 1000),
            pocket: String(format: "%.0f ms", pocketGap * 1000)
        )
        print("===================================================")
        print(pocketResult.gaps.contains(where: { $0 > 0.05 })
            ? "\nPocketTTS: speech GAPS between chunks on this reply — synthesis of a later "
                + "chunk is not ready before the earlier one finishes playing."
            : "\nPocketTTS: no gap over 50ms detected between chunks on this reply.")
    }

    /// `%@` does not reliably honour a width modifier.
    private static func printSummaryRow(label: String, system: String, pocket: String) {
        func pad(_ s: String, _ width: Int) -> String {
            s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
        }
        print("\(pad(label, 24)) \(pad(system, 18)) \(pad(pocket, 18))")
    }

    struct BenchResult {
        var firstAudio: TimeInterval
        var loadSeconds: TimeInterval
        var memoryDeltaMB: Double
        /// Silence between chunk `i` finishing and chunk `i + 1` starting.
        var gaps: [TimeInterval]

        var synthDurations: [TimeInterval] = []
        /// Denominator of the realtime factor; above 1.0 no buffering keeps up.
        var audioDurations: [TimeInterval] = []
        /// Warm-up synthesis kept apart, so CoreML's first-prediction compile is not counted in chunk 0.
        var warmUpSeconds: TimeInterval = 0

        var realtimeFactor: Double {
            let synth = synthDurations.reduce(0, +)
            let audio = audioDurations.reduce(0, +)
            return audio > 0 ? synth / audio : 0
        }
    }

    /// Guarded for a chunk whose audio duration was never recorded.
    private static func rtf(_ synth: TimeInterval, _ audio: TimeInterval) -> Double {
        audio > 0 ? synth / audio : 0
    }

    // MARK: - System voice

    /// One utterance per chunk, awaited before the next, as `SpeechQueue.drain` does.
    static func benchSystemVoice(chunks: [SpeechChunk]) async -> BenchResult {
        print("--- system voice (AVSpeechSynthesizer) ---")
        let before = residentMegabytes()
        let probe = SequentialSpeechProbe()
        let benchStart = Date()
        for chunk in chunks {
            await probe.speak(chunk.text)
        }
        let after = residentMegabytes()

        let starts = probe.starts
        let finishes = probe.finishes
        let firstAudio = starts.first.map { $0.timeIntervalSince(benchStart) } ?? 0
        var gaps: [TimeInterval] = []
        for i in 1..<max(starts.count, 1) where i < starts.count && i - 1 < finishes.count {
            gaps.append(max(0, starts[i].timeIntervalSince(finishes[i - 1])))
        }
        for (i, gap) in gaps.enumerated() {
            print(String(format: "  chunk %d → %d gap: %.0f ms", i, i + 1, gap * 1000))
        }
        print(String(format: "  time to first audio: %.0f ms", firstAudio * 1000))
        print(String(format: "  memory delta: %.0f MB (%.0f → %.0f)", after - before, before, after))

        return BenchResult(firstAudio: firstAudio, loadSeconds: 0, memoryDeltaMB: after - before, gaps: gaps)
    }

    // MARK: - PocketTTS

    /// Sequential like `PocketTtsUtterancePlayer`, so chunk N+1's synthesis time is the gap a listener hears.
    static func benchPocketTTS(
        chunks: [SpeechChunk],
        warmUp: Bool,
        manager: PocketTtsManager? = nil
    ) async -> BenchResult {
        print("--- PocketTTS buffered synthesize(text:)\(warmUp ? ", warmed" : ", cold (shipped path)") ---")
        let beforeLoad = residentMegabytes()
        let manager = manager ?? PocketTtsManager()
        let loadStart = Date()
        do {
            try await manager.initialize()
        } catch {
            print("  FAIL — PocketTTS did not load: \(error)")
            print("  (this is exactly the case FallbackUtterancePlayer degrades to the system voice for)")
            return BenchResult(firstAudio: 0, loadSeconds: 0, memoryDeltaMB: 0, gaps: [])
        }
        let loadSeconds = Date().timeIntervalSince(loadStart)
        let afterLoad = residentMegabytes()
        print(String(format: "  cold load: %.2f s", loadSeconds))
        print(String(format: "  memory delta from load: %.0f MB (%.0f → %.0f)",
                     afterLoad - beforeLoad, beforeLoad, afterLoad))

        // Warm-up: CoreML specialises each graph on its first prediction.
        var warmUpSeconds: TimeInterval = 0
        if warmUp {
            let warmStart = Date()
            _ = try? await manager.synthesize(text: "Initialization warm-up.")
            warmUpSeconds = Date().timeIntervalSince(warmStart)
            print(String(format: "  warm-up synthesis (not counted below): %.0f ms", warmUpSeconds * 1000))
        }

        var starts: [Date] = []
        var finishes: [Date] = []
        var synthDurations: [TimeInterval] = []
        var audioDurations: [TimeInterval] = []
        let benchStart = Date()

        for (i, chunk) in chunks.enumerated() {
            let synthStart = Date()
            let data: Data
            do {
                data = try await manager.synthesize(text: chunk.text)
            } catch {
                print("  FAIL — chunk \(i) synthesis threw: \(error)")
                break
            }
            let synthEnd = Date()
            synthDurations.append(synthEnd.timeIntervalSince(synthStart))

            guard let played = await PocketPlaybackDelegate.playToEnd(data) else {
                print("  FAIL — chunk \(i) produced audio AVAudioPlayer could not decode")
                break
            }
            audioDurations.append(played.duration)
            starts.append(played.started)
            finishes.append(Date())
        }

        let afterAll = residentMegabytes()
        let firstAudio = starts.first.map { $0.timeIntervalSince(benchStart) } ?? 0
        var gaps: [TimeInterval] = []
        for i in 1..<max(starts.count, 1) where i < starts.count && i - 1 < finishes.count {
            gaps.append(max(0, starts[i].timeIntervalSince(finishes[i - 1])))
        }

        for (i, duration) in synthDurations.enumerated() {
            let gapNote = i > 0 && i - 1 < gaps.count
                ? String(format: " (gap after previous chunk: %.0f ms)", gaps[i - 1] * 1000) : ""
            let audio = i < audioDurations.count ? audioDurations[i] : 0
            print(String(format: "  chunk %d synthesis: %6.0f ms  audio: %6.0f ms  RTF: %5.2fx%@",
                         i, duration * 1000, audio * 1000, rtf(duration, audio), gapNote))
        }
        print(String(format: "  time to first audio: %.0f ms", firstAudio * 1000))
        print(String(format: "  aggregate RTF: %.2fx (%.1f s generated for %.1f s of speech)",
                     rtf(synthDurations.reduce(0, +), audioDurations.reduce(0, +)),
                     synthDurations.reduce(0, +), audioDurations.reduce(0, +)))
        print(String(format: "  memory delta (load + first chunk): %.0f MB (%.0f → %.0f)",
                     afterAll - beforeLoad, beforeLoad, afterAll))

        return BenchResult(
            firstAudio: firstAudio, loadSeconds: loadSeconds,
            memoryDeltaMB: afterAll - beforeLoad, gaps: gaps,
            synthDurations: synthDurations, audioDurations: audioDurations,
            warmUpSeconds: warmUpSeconds
        )
    }

    // MARK: - PocketTTS, the session API the documentation actually recommends

    /// A session prefills the voice once and keeps decoder state across utterances; timed per 80 ms frame.
    static func benchPocketSession(chunks: [SpeechChunk]) async -> BenchResult {
        print("--- PocketTTS session makeSession()/enqueue() ---")
        let beforeLoad = residentMegabytes()
        let manager = PocketTtsManager()
        let loadStart = Date()
        do {
            try await manager.initialize()
        } catch {
            print("  FAIL — PocketTTS did not load: \(error)")
            return BenchResult(firstAudio: 0, loadSeconds: 0, memoryDeltaMB: 0, gaps: [])
        }
        let loadSeconds = Date().timeIntervalSince(loadStart)
        print(String(format: "  cold load: %.2f s", loadSeconds))

        // Warm-up on a throwaway session so the measured one is created fresh.
        let warmStart = Date()
        do {
            let warm = try await manager.makeSession()
            warm.enqueue("Initialization warm-up.")
            warm.finish()
            for try await _ in warm.frames {}
        } catch {
            print("  warm-up session failed: \(error)")
        }
        let warmUpSeconds = Date().timeIntervalSince(warmStart)
        print(String(format: "  warm-up session (not counted below): %.0f ms", warmUpSeconds * 1000))

        let sessionStart = Date()
        let session: PocketTtsSession
        do {
            session = try await manager.makeSession()
        } catch {
            print("  FAIL — makeSession threw: \(error)")
            return BenchResult(firstAudio: 0, loadSeconds: loadSeconds, memoryDeltaMB: 0, gaps: [])
        }
        let voicePrefill = Date().timeIntervalSince(sessionStart)
        print(String(format: "  session create (voice prefill, paid ONCE): %.0f ms", voicePrefill * 1000))

        let benchStart = Date()
        for chunk in chunks { session.enqueue(chunk.text) }
        session.finish()

        // 1920 samples per frame at 24 kHz.
        let frameSeconds = 1920.0 / 24000.0
        var firstFrameAt: Date?
        var framesPerUtterance: [Int: Int] = [:]
        var firstFrameOfUtterance: [Int: Date] = [:]
        var lastFrameOfUtterance: [Int: Date] = [:]
        var totalFrames = 0

        do {
            for try await frame in session.frames {
                let now = Date()
                if firstFrameAt == nil { firstFrameAt = now }
                totalFrames += 1
                let u = frame.utteranceIndex ?? 0
                framesPerUtterance[u, default: 0] += 1
                if firstFrameOfUtterance[u] == nil { firstFrameOfUtterance[u] = now }
                lastFrameOfUtterance[u] = now
            }
        } catch {
            print("  FAIL — frame stream threw: \(error)")
        }

        let generationSeconds = Date().timeIntervalSince(benchStart)
        let afterAll = residentMegabytes()
        let firstAudio = firstFrameAt.map { $0.timeIntervalSince(benchStart) } ?? 0
        let audioSeconds = Double(totalFrames) * frameSeconds

        var synthDurations: [TimeInterval] = []
        var audioDurations: [TimeInterval] = []
        for u in framesPerUtterance.keys.sorted() {
            guard let first = firstFrameOfUtterance[u], let last = lastFrameOfUtterance[u] else { continue }
            let wall = last.timeIntervalSince(first)
            let spoken = Double(framesPerUtterance[u] ?? 0) * frameSeconds
            synthDurations.append(wall)
            audioDurations.append(spoken)
            print(String(format: "  utterance %d: generated in %6.0f ms  audio: %6.0f ms  RTF: %5.2fx",
                         u, wall * 1000, spoken * 1000, rtf(wall, spoken)))
        }

        print(String(format: "  time to first audio (first frame): %.0f ms", firstAudio * 1000))
        print(String(format: "  aggregate RTF: %.2fx (%.1f s generated for %.1f s of speech)",
                     rtf(generationSeconds, audioSeconds), generationSeconds, audioSeconds))
        print(String(format: "  memory delta: %.0f MB", afterAll - beforeLoad))

        // One continuous frame stream: no chunk boundary to gap across; the RTF decides.
        return BenchResult(
            firstAudio: firstAudio, loadSeconds: loadSeconds,
            memoryDeltaMB: afterAll - beforeLoad, gaps: [],
            synthDurations: synthDurations, audioDurations: audioDurations,
            warmUpSeconds: warmUpSeconds
        )
    }
}

/// Records every `didStart`/`didFinish`, not just the first.
private final class SequentialSpeechProbe: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Void, Never>?

    private(set) var starts: [Date] = []
    private(set) var finishes: [Date] = []

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) async {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.55 // Matches `SystemUtterancePlayer`'s 145 wpm.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            synthesizer.speak(utterance)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        starts.append(Date())
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishes.append(Date())
        resume()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishes.append(Date())
        resume()
    }

    private func resume() {
        continuation?.resume()
        continuation = nil
    }
}

/// Main actor: the macOS 27 SDK isolates `AVAudioPlayerDelegate` there, and a player made elsewhere cannot be sent.
@MainActor
private final class PocketPlaybackDelegate: NSObject, @preconcurrency AVAudioPlayerDelegate {
    private var continuation: CheckedContinuation<Void, Never>?

    static func playToEnd(_ data: Data) async -> (duration: TimeInterval, started: Date)? {
        guard let player = try? AVAudioPlayer(data: data) else { return nil }
        let delegate = PocketPlaybackDelegate()
        player.delegate = delegate
        let started = Date()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            delegate.continuation = continuation
            player.play()
        }
        withExtendedLifetime(delegate) {}
        return (player.duration, started)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        continuation?.resume()
        continuation = nil
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        continuation?.resume()
        continuation = nil
    }
}
