import Base
import Stage
import FluidAudio
import Foundation

// Replays one real reply with its recorded delta timing through `SpeechChunker` into PocketTTS and prints chunk boundaries, gaps and RTF.
extension VoiceCheck {

    /// Real arrival pattern from a session log, so time-to-first-audio is paid on the LLM's schedule.
    static let chunkPolicyDeltas: [(offsetMilliseconds: Int, text: String)] = [
        (0, "The"),
        (320, " last thing we did was launch"),
        (632, " Canvas with `CANVAS_TRACE=1` so I could read your voice timings afterward"),
        (948, ". You had a couple of turns with the push-to-talk button — your second turn gave us"),
        (1267, " real measurements: 676 ms for ASR, 1,377 ms for the LLM round-trip, and 511"),
        (1359, " ms for synthesis and audio out, totaling 2,564 ms from when you stopped speaking"),
        (1359, " to first audio."),
    ]

    static let chunkPolicyFlushOffsetMilliseconds = 1751

    static func runChunkPolicyBench(policy: String) async {
        let chunker: SpeechChunker
        switch policy {
        case "before":
            chunker = SpeechChunker(firstChunkCharacters: 80, maximumCharacters: 180)
        case "after":
            // Built through `init(settings:)` so the measured policy is the one the app builds.
            chunker = SpeechChunker(
                settings: VoiceTuningSettings(firstChunkCharacters: 80, ttsEngine: .pocket))
        default:
            print("FAIL — unknown chunk policy '\(policy)' (expected 'before' or 'after')")
            return
        }

        print("--- PocketTTS chunk policy: \(policy) ---")
        let manager = PocketTtsManager()
        do {
            try await manager.initialize()
        } catch {
            print("  FAIL — PocketTTS did not load: \(error)")
            return
        }

        // Warm-up synthesis: CoreML specialises each graph on its first prediction.
        do {
            let warm = try await manager.makeSession()
            warm.enqueue("Initialization warm up.")
            warm.finish()
            for try await _ in warm.frames {}
        } catch {
            print("  warm-up session failed: \(error)")
        }

        let session: PocketTtsSession
        do {
            session = try await manager.makeSession()
        } catch {
            print("  FAIL — makeSession threw: \(error)")
            return
        }

        // Started before any text is enqueued, so the first frame's time is real.
        let recorder = FrameRecorder()
        let consumer = Task {
            do {
                for try await frame in session.frames {
                    await recorder.record(
                        samples: frame.samples.count,
                        utterance: frame.utteranceIndex ?? 0,
                        chunk: frame.chunkIndex)
                }
            } catch {
                print("  frame stream threw: \(error)")
            }
        }

        var emitted: [(atMilliseconds: Int, chunk: SpeechChunk)] = []
        let start = Date()
        var localChunker = chunker

        for delta in chunkPolicyDeltas {
            await sleepUntil(start: start, offsetMilliseconds: delta.offsetMilliseconds)
            for chunk in localChunker.accept(delta.text) {
                let at = Int(Date().timeIntervalSince(start) * 1000)
                emitted.append((at, chunk))
                session.enqueue(chunk.text)
            }
        }
        await sleepUntil(start: start, offsetMilliseconds: chunkPolicyFlushOffsetMilliseconds)
        if let tail = localChunker.flush() {
            let at = Int(Date().timeIntervalSince(start) * 1000)
            emitted.append((at, tail))
            session.enqueue(tail.text)
        }
        session.finish()
        await consumer.value

        print("\n  SpeechChunker emitted \(emitted.count) chunk(s):")
        for (index, item) in emitted.enumerated() {
            print(String(
                format: "    [%d] +%4d ms  midSentence=%-5@  '%@'",
                index, item.atMilliseconds, String(item.chunk.isMidSentence), item.chunk.text))
        }

        let report = await recorder.report(start: start)
        print("")
        print(String(format: "  time to first audio (first LLM delta → first PCM frame): %.0f ms",
                     report.firstFrameSeconds * 1000))
        print(String(format: "  total speech generated: %.2f s in %.2f s wall — aggregate RTF %.2fx",
                     report.spokenSeconds, report.wallSeconds,
                     report.spokenSeconds > 0 ? report.wallSeconds / report.spokenSeconds : 0))
        let units = report.chunkIndices.joined(separator: " ")
        print("  PocketTTS units it generated across: \(units)")
        print("  inter-frame gaps over 120 ms (VoiceDebugObserver's own threshold):")
        if report.gaps.isEmpty {
            print("    none")
        } else {
            for gap in report.gaps {
                print(String(format: "    %4.0f ms before frame %d%@",
                             gap.milliseconds, gap.frameIndex,
                             gap.crossesChunkBoundary ? "  (at a PocketTTS chunk seam)" : "  (mid-chunk)"))
            }
        }
        let seams = report.gaps.filter(\.crossesChunkBoundary)
        let midChunk = report.gaps.filter { !$0.crossesChunkBoundary }
        print(String(format: "  gaps at chunk seams: %d (%.0f ms total)  mid-chunk: %d (%.0f ms total)",
                     seams.count, seams.reduce(0) { $0 + $1.milliseconds },
                     midChunk.count, midChunk.reduce(0) { $0 + $1.milliseconds }))
    }

    /// Returns at once if the moment has passed, so a slow chunk does not shift the schedule.
    private static func sleepUntil(start: Date, offsetMilliseconds: Int) async {
        let target = start.addingTimeInterval(Double(offsetMilliseconds) / 1000)
        let remaining = target.timeIntervalSinceNow
        guard remaining > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
    }
}

private actor FrameRecorder {
    struct Gap {
        let milliseconds: Double
        let frameIndex: Int
        let crossesChunkBoundary: Bool
    }

    struct Report {
        let firstFrameSeconds: TimeInterval
        let spokenSeconds: TimeInterval
        let wallSeconds: TimeInterval
        let gaps: [Gap]
        let chunkIndices: [String]
    }

    private var arrivals: [Date] = []
    /// Keyed by utterance and chunk: `PocketTtsSession` restarts `chunkIndex` at 0 per utterance.
    private var units: [String] = []
    private var totalSamples = 0

    func record(samples: Int, utterance: Int, chunk: Int) {
        arrivals.append(Date())
        units.append("u\(utterance)c\(chunk)")
        totalSamples += samples
    }

    func report(start: Date) -> Report {
        var gaps: [Gap] = []
        for index in 1..<max(arrivals.count, 1) where index < arrivals.count {
            let milliseconds = arrivals[index].timeIntervalSince(arrivals[index - 1]) * 1000
            guard milliseconds > 120 else { continue }
            gaps.append(Gap(
                milliseconds: milliseconds,
                frameIndex: index,
                crossesChunkBoundary: units[index] != units[index - 1]
            ))
        }
        let first = arrivals.first.map { $0.timeIntervalSince(start) } ?? 0
        let last = arrivals.last.map { $0.timeIntervalSince(start) } ?? 0
        var seen: [String] = []
        for unit in units where seen.last != unit { seen.append(unit) }
        return Report(
            firstFrameSeconds: first,
            spokenSeconds: Double(totalSamples) / 24_000,
            wallSeconds: max(0, last - first),
            gaps: gaps,
            chunkIndices: seen
        )
    }
}
