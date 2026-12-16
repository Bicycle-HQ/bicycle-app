import FluidAudio
import Foundation

// A turn shorter than chunk + right context gets no forward pass; this sweeps that trigger, one config per run because pacing is real-time.
extension VoiceCheck {

    /// The fields every fixture set's `script.json` shares; `Script.Clip` needs TC1-only fields.
    struct SweepClip: Decodable {
        let id: String
        let file: String
        let text: String

        func url(in fixtures: URL) -> URL { fixtures.appendingPathComponent(file) }
    }

    private struct SweepScript: Decodable {
        let clips: [SweepClip]
    }

    struct SweepSet {
        let name: String
        let directory: URL
        let clips: [SweepClip]
    }

    /// Clips whose `text` is a description, not the words spoken.
    static let sweepNonVerbatimClips: Set<String> = ["09-monologue", "10-noise-then-silence"]

    static let sweepShortClips: Set<String> = [
        "03-short-fluent", "04-shortest", "08-barge-in", "15-yes", "16-no", "17-stop",
        "01-midpause-700ms", "02-midpause-1500ms", "04-control-fluent", "05-trailing-hesitation",
    ]

    /// An unconfirmed window overwrites the previous one, so short windows run at `confirmationThreshold: 0.0`.
    static let sweepConfigs: [(label: String, config: SlidingWindowAsrConfig)] = [
        (
            "t4.0-shipped",
            SlidingWindowAsrConfig(
                chunkSeconds: 3.0, hypothesisChunkSeconds: 0.5,
                leftContextSeconds: 1.0, rightContextSeconds: 1.0,
                minContextForConfirmation: 2.0, confirmationThreshold: 0.85)
        ),
        (
            "t3.0-c85",
            SlidingWindowAsrConfig(
                chunkSeconds: 2.5, hypothesisChunkSeconds: 0.5,
                leftContextSeconds: 1.0, rightContextSeconds: 0.5,
                minContextForConfirmation: 1.6, confirmationThreshold: 0.85)
        ),
        (
            "t2.0-c85",           // the collapse, kept in the table as evidence
            SlidingWindowAsrConfig(
                chunkSeconds: 1.5, hypothesisChunkSeconds: 0.5,
                leftContextSeconds: 1.0, rightContextSeconds: 0.5,
                minContextForConfirmation: 1.2, confirmationThreshold: 0.85)
        ),
        (
            "t3.0-c00",
            SlidingWindowAsrConfig(
                chunkSeconds: 2.5, hypothesisChunkSeconds: 0.5,
                leftContextSeconds: 1.0, rightContextSeconds: 0.5,
                minContextForConfirmation: 0.5, confirmationThreshold: 0.0)
        ),
        (
            "t2.5-c00",
            SlidingWindowAsrConfig(
                chunkSeconds: 2.0, hypothesisChunkSeconds: 0.5,
                leftContextSeconds: 1.0, rightContextSeconds: 0.5,
                minContextForConfirmation: 0.5, confirmationThreshold: 0.0)
        ),
        (
            "t2.0-c00",
            SlidingWindowAsrConfig(
                chunkSeconds: 1.5, hypothesisChunkSeconds: 0.5,
                leftContextSeconds: 1.0, rightContextSeconds: 0.5,
                minContextForConfirmation: 0.5, confirmationThreshold: 0.0)
        ),
        (
            "t1.5-c00",
            SlidingWindowAsrConfig(
                chunkSeconds: 1.2, hypothesisChunkSeconds: 0.4,
                leftContextSeconds: 1.0, rightContextSeconds: 0.3,
                minContextForConfirmation: 0.5, confirmationThreshold: 0.0)
        ),
        (
            "t1.0-c00",
            SlidingWindowAsrConfig(
                chunkSeconds: 0.8, hypothesisChunkSeconds: 0.3,
                leftContextSeconds: 1.0, rightContextSeconds: 0.2,
                minContextForConfirmation: 0.4, confirmationThreshold: 0.0)
        ),
        (
            "t0.7-c00",
            SlidingWindowAsrConfig(
                chunkSeconds: 0.5, hypothesisChunkSeconds: 0.25,
                leftContextSeconds: 1.0, rightContextSeconds: 0.2,
                minContextForConfirmation: 0.3, confirmationThreshold: 0.0)
        ),
    ]

    struct SweepClipResult {
        let set: String
        let clipID: String
        let text: String
        let reference: String
        let wordErrorRate: Double?
        var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    static func runParakeetWindowSweep(
        sets: [SweepSet], configLabels: [String], clipIDs: [String] = []
    ) async throws {
        let configs = sweepConfigs.filter { configLabels.isEmpty || configLabels.contains($0.label) }
        guard !configs.isEmpty else {
            print("FAIL — no config matched \(configLabels). Known: "
                + sweepConfigs.map(\.label).joined(separator: ", "))
            return
        }

        let totalClips = sets.reduce(0) { $0 + $1.clips.count }
        print("Parakeet window sweep — \(configs.count) config(s) × \(totalClips) clip(s)")
        for set in sets { print("  set \(set.name): \(set.clips.count) clips from \(set.directory.path)") }

        for (label, config) in configs {
            try config.validate()
            let trigger = config.chunkSeconds + config.rightContextSeconds
            print(String(
                format: "\n=== %@ — chunk %.2fs + right %.2fs = trigger %.2fs, minConf %.2fs ===",
                label, config.chunkSeconds, config.rightContextSeconds, trigger,
                config.minContextForConfirmation))

            let manager = SlidingWindowAsrManager(config: config)
            let loadStart = Date()
            let models = try await AsrModels.downloadAndLoad()
            try await manager.loadModels(models)
            try await manager.startStreaming()
            print(String(format: "  loaded in %.1fs", Date().timeIntervalSince(loadStart)))

            var results: [SweepClipResult] = []
            for set in sets {
                for clip in set.clips where clipIDs.isEmpty || clipIDs.contains(clip.id) {
                    let text = try await transcribeOneClip(clip, in: set.directory, manager: manager)
                    let reference = sweepReference(clip.text)
                    let wer = sweepNonVerbatimClips.contains(clip.id)
                        ? nil : wordErrorRate(hypothesis: text, reference: reference)
                    results.append(SweepClipResult(
                        set: set.name, clipID: clip.id, text: text,
                        reference: reference, wordErrorRate: wer))
                }
            }
            await manager.cancel()

            printSweepTable(label: label, trigger: trigger, results: results)
        }
    }

    /// Paced at wall-clock: `streamAudio` feeds a background decoder that must catch up before reading back.
    private static func transcribeOneClip(
        _ clip: SweepClip, in directory: URL, manager: SlidingWindowAsrManager
    ) async throws -> String {
        try await manager.reset()

        let sliceMs = 160
        var latest = ""
        for slice in try WavReader.slices(of: clip.url(in: directory), milliseconds: sliceMs) {
            guard let buffer = pcmBuffer(for: slice) else { continue }
            await manager.streamAudio(buffer)
            try? await Task.sleep(nanoseconds: UInt64(sliceMs) * 1_000_000)
            latest = await sweepCurrentText(manager)
        }

        // A fixed settle for every config; an early exit scores a slow decoder as empty.
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            latest = await sweepCurrentText(manager)
        }
        return latest
    }

    /// Confirmed plus volatile, as the app reads it.
    private static func sweepCurrentText(_ manager: SlidingWindowAsrManager) async -> String {
        let confirmed = await manager.confirmedTranscript
        let volatile = await manager.volatileTranscript
        return [confirmed, volatile].filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips `[700 ms]` pause markers from the reference text.
    private static func sweepReference(_ text: String) -> String {
        var out = ""
        var depth = 0
        for character in text {
            if character == "[" { depth += 1; continue }
            if character == "]" { depth = max(0, depth - 1); continue }
            if depth == 0 { out.append(character) }
        }
        return out
    }

    /// `%-29@` ignores the width flag on this platform.
    private static func sweepPad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }

    private static func printSweepTable(label: String, trigger: Double, results: [SweepClipResult]) {
        print(sweepPad("clip", 26) + sweepPad("set", 10) + sweepPad("empty", 7)
            + sweepPad("WER", 6) + "text")
        for r in results {
            let wer = r.wordErrorRate.map { String(format: "%.2f", $0) } ?? "n/a"
            print(sweepPad(r.clipID, 26) + sweepPad(r.set, 10)
                + sweepPad(r.isEmpty ? "EMPTY" : "", 7) + sweepPad(wer, 6)
                + "\"\(r.text.prefix(58))\"")
        }

        func line(_ name: String, _ subset: [SweepClipResult]) {
            let scored = subset.compactMap(\.wordErrorRate)
            let mean = scored.isEmpty ? 0.0 : scored.reduce(0, +) / Double(scored.count)
            let empties = subset.filter(\.isEmpty).count
            print("  " + sweepPad(name, 16)
                + String(format: "meanWER %.3f (n=%2d)   empty %2d/%d",
                         mean, scored.count, empties, subset.count))
        }

        print(String(format: "── %@ (trigger %.2fs) ──", label, trigger))
        line("ALL", results)
        line("short clips", results.filter { sweepShortClips.contains($0.clipID) })
        line("longer clips", results.filter { !sweepShortClips.contains($0.clipID) })
        for set in Set(results.map(\.set)).sorted() {
            line("set \(set)", results.filter { $0.set == set })
        }
    }

    static func loadSweepSet(name: String, directory: URL) throws -> SweepSet {
        let data = try Data(contentsOf: directory.appendingPathComponent("script.json"))
        let script = try JSONDecoder().decode(SweepScript.self, from: data)
        return SweepSet(name: name, directory: directory, clips: script.clips)
    }
}
