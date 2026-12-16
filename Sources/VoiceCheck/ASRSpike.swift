import AVFoundation
import Base
import FluidAudio
import Foundation

// Drives the FluidAudio managers directly: `VoiceCheck` cannot import `CanvasMac`, and a stored closure over `AVAudioPCMBuffer` trips Swift 6 sendability.

extension VoiceCheck {

    struct ClipSpikeResult {
        let clipID: String
        let onsetMs: Int?
        let firstPartialFromOnsetMs: Int?
        let revisions: Int
        let finalText: String
        let referenceText: String
        let wordErrorRate: Double?
        let language: String
    }

    /// Clips whose `text` is a description, not the words spoken; excluded from WER.
    static let nonVerbatimReferenceClips: Set<String> = ["09-monologue", "10-noise-then-silence"]

    static func runASRSpike(fixtures: URL, clipIDs: [String]) async throws {
        let script = try Script.load(fixtures)
        let clips = script.clips.filter { clipIDs.isEmpty || clipIDs.contains($0.id) }

        print("loading VAD (onset + contention baseline)…")
        let vad = try await VadManager()

        print("loading EOU 120M (parakeet-realtime-eou-120m, English only)…")
        let eouLoadStart = Date()
        let eouManager = StreamingEouAsrManager(chunkSize: .ms160, eouDebounceMs: 1_280)
        let modelsRoot = MLModelConfigurationUtils.defaultModelsDirectory()
        try await ModelHub.download(.parakeetEou160, to: modelsRoot)
        let eouDir = modelsRoot.appendingPathComponent(Repo.parakeetEou160.folderName, isDirectory: true)
        try await eouManager.loadModels(from: eouDir)
        print(String(format: "  loaded in %.1fs", Date().timeIntervalSince(eouLoadStart)))

        print("loading Parakeet 0.6B (parakeet-tdt-0.6b-v3, 25 languages)…")
        let parakeetLoadStart = Date()
        let asrModels = try await AsrModels.downloadAndLoad()
        // Not `.default`: it never confirms below 10 s of audio, longer than a conversational turn.
        let turnSizedConfig = SlidingWindowAsrConfig(
            chunkSeconds: 3.0, hypothesisChunkSeconds: 0.5,
            leftContextSeconds: 1.0, rightContextSeconds: 1.0,
            minContextForConfirmation: 2.0, confirmationThreshold: 0.85
        )
        let slidingManager = SlidingWindowAsrManager(config: turnSizedConfig)
        try await slidingManager.loadModels(asrModels)
        try await slidingManager.startStreaming()
        print(String(format: "  loaded in %.1fs", Date().timeIntervalSince(parakeetLoadStart)))

        print("\n=== EOU 120M ===")
        var eouResults: [ClipSpikeResult] = []
        for clip in clips {
            await eouManager.reset()
            let onsetMs = try await onset(of: clip, fixtures: fixtures, vad: vad)

            var firstPartialMs: Int?
            var revisions = 0
            var previous = ""
            for (i, slice) in try WavReader.slices(of: clip.url(in: fixtures), milliseconds: 160).enumerated() {
                guard let buffer = pcmBuffer(for: slice) else { continue }
                _ = try await eouManager.process(audioBuffer: buffer)
                let trimmed = await eouManager.getPartialTranscript()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let audioMs = (i + 1) * 160
                if firstPartialMs == nil { firstPartialMs = audioMs }
                if !previous.isEmpty, !trimmed.hasPrefix(previous) { revisions += 1 }
                previous = trimmed
            }
            let final = ((try? await eouManager.finish()) ?? previous)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            eouResults.append(spikeResult(
                clip: clip, onsetMs: onsetMs, firstPartialMs: firstPartialMs,
                revisions: revisions, finalText: final
            ))
        }
        printTable(eouResults)

        print("\n=== Parakeet 0.6B ===")
        // `streamAudio` is fire-and-forget into a background decoder, so feed at real-time pace and poll until stable.
        var parakeetResults: [ClipSpikeResult] = []
        for clip in clips {
            try await slidingManager.reset()
            let onsetMs = try await onset(of: clip, fixtures: fixtures, vad: vad)

            var firstPartialMs: Int?
            var revisions = 0
            var previous = ""
            let sliceMs = 160
            for (i, slice) in try WavReader.slices(of: clip.url(in: fixtures), milliseconds: sliceMs).enumerated() {
                guard let buffer = pcmBuffer(for: slice) else { continue }
                await slidingManager.streamAudio(buffer)
                try? await Task.sleep(nanoseconds: UInt64(sliceMs) * 1_000_000)

                let trimmed = await currentText(slidingManager)
                guard !trimmed.isEmpty else { continue }
                let audioMs = (i + 1) * sliceMs
                if firstPartialMs == nil { firstPartialMs = audioMs }
                if !previous.isEmpty, !trimmed.hasPrefix(previous) { revisions += 1 }
                previous = trimmed
            }

            // Settle: the background decoder may still be on this clip's tail.
            var settled = previous
            var stableRounds = 0
            for _ in 0..<40 where stableRounds < 3 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                let now = await currentText(slidingManager)
                if now == settled {
                    stableRounds += 1
                } else {
                    stableRounds = 0
                    settled = now
                    if firstPartialMs == nil, !now.isEmpty {
                        firstPartialMs = (try? WavReader.samples(of: clip.url(in: fixtures)).count)
                            .map { Int(Double($0) / 16.0) } // ms at 16kHz
                    }
                    if !previous.isEmpty, !now.hasPrefix(previous) { revisions += 1 }
                    previous = now
                }
            }

            parakeetResults.append(spikeResult(
                clip: clip, onsetMs: onsetMs, firstPartialMs: firstPartialMs,
                revisions: revisions, finalText: settled
            ))
        }
        printTable(parakeetResults)

        // ANE contention: Silero idle vs classifying the same audio concurrently.
        print("\n=== ANE contention (EOU decode wall time, Silero idle vs resident) ===")
        await eouManager.reset()
        let withoutVadStart = Date()
        for clip in clips {
            await eouManager.reset()
            for slice in try WavReader.slices(of: clip.url(in: fixtures), milliseconds: 160) {
                guard let buffer = pcmBuffer(for: slice) else { continue }
                _ = try await eouManager.process(audioBuffer: buffer)
            }
        }
        let withoutVadSeconds = Date().timeIntervalSince(withoutVadStart)

        await eouManager.reset()
        let withVadStart = Date()
        for clip in clips {
            await eouManager.reset()
            let samples = try WavReader.samples(of: clip.url(in: fixtures))
            async let vadWork: [VadResult]? = try? await vad.process(samples)
            for slice in try WavReader.slices(of: clip.url(in: fixtures), milliseconds: 160) {
                guard let buffer = pcmBuffer(for: slice) else { continue }
                _ = try await eouManager.process(audioBuffer: buffer)
            }
            _ = await vadWork
        }
        let withVadSeconds = Date().timeIntervalSince(withVadStart)

        let contentionPercent = withoutVadSeconds > 0
            ? (withVadSeconds - withoutVadSeconds) / withoutVadSeconds * 100 : 0
        print(String(format: "  Silero idle:     %.2fs total across %d clips", withoutVadSeconds, clips.count))
        print(String(format: "  Silero resident: %.2fs total across %d clips", withVadSeconds, clips.count))
        print(String(format: "  delta: %+.1f%%", contentionPercent))
        print(
            "  NOTE: this is a two-model floor (ASR + VAD). PocketTTS is a third claimant and "
                + "barge-in makes ASR and TTS overlap by design — worst-case contention is three "
                + "models, not two. This number is not that ceiling.")
    }

    private static func spikeResult(
        clip: Script.Clip, onsetMs: Int?, firstPartialMs: Int?, revisions: Int, finalText: String
    ) -> ClipSpikeResult {
        let delta = firstPartialMs.flatMap { partialMs -> Int? in
            guard let onsetMs else { return nil }
            return max(0, partialMs - onsetMs)
        }
        let wer = nonVerbatimReferenceClips.contains(clip.id)
            ? nil : wordErrorRate(hypothesis: finalText, reference: clip.text)
        return ClipSpikeResult(
            clipID: clip.id, onsetMs: onsetMs, firstPartialFromOnsetMs: delta,
            revisions: revisions, finalText: finalText, referenceText: clip.text,
            wordErrorRate: wer, language: clip.language
        )
    }

    /// Confirmed plus volatile, matching `finish()`'s own reconstruction.
    private static func currentText(_ manager: SlidingWindowAsrManager) async -> String {
        let confirmed = await manager.confirmedTranscript
        let volatile = await manager.volatileTranscript
        return [confirmed, volatile].filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Two consecutive above-threshold VAD chunks, as `SpeechOnsetGate` does; inlined to avoid a `CanvasCore` pipeline dependency.
    private static func onset(of clip: Script.Clip, fixtures: URL, vad: VadManager) async throws -> Int? {
        let samples = try WavReader.samples(of: clip.url(in: fixtures))
        let results = try await vad.process(samples)
        let chunkMs = Int((Double(VadManager.chunkSize) / Double(VadManager.sampleRate) * 1_000).rounded())
        var run = 0
        for (i, result) in results.enumerated() {
            run = result.isVoiceActive ? run + 1 : 0
            if run >= 2 { return (i + 1) * chunkMs }
        }
        return nil
    }

    private static func printTable(_ results: [ClipSpikeResult]) {
        print("clip                     lang   onsetMs  firstPartialΔ  revisions  WER    text")
        for r in results {
            let onset = r.onsetMs.map(String.init) ?? "—"
            let delta = r.firstPartialFromOnsetMs.map(String.init) ?? "never"
            let wer = r.wordErrorRate.map { String(format: "%.2f", $0) } ?? "n/a"
            print(String(
                format: "%-24@ %-6@ %8@ %13@ %10d %6@  \"%@\"",
                r.clipID as NSString, r.language as NSString, onset as NSString, delta as NSString,
                r.revisions, wer as NSString, r.finalText.prefix(60) as NSString))
        }
        let withPartial = results.filter { $0.firstPartialFromOnsetMs != nil }
        let avgDelta = withPartial.isEmpty ? 0 :
            withPartial.compactMap(\.firstPartialFromOnsetMs).reduce(0, +) / withPartial.count
        let avgRevisions = results.isEmpty ? 0.0 :
            Double(results.map(\.revisions).reduce(0, +)) / Double(results.count)
        let scored = results.compactMap(\.wordErrorRate)
        let avgWER = scored.isEmpty ? 0.0 : scored.reduce(0, +) / Double(scored.count)
        print(String(
            format: "  mean firstPartialΔ=%dms (n=%d/%d had one)  mean revisions=%.1f  mean WER=%.2f (n=%d scored)",
            avgDelta, withPartial.count, results.count, avgRevisions, avgWER, scored.count))
    }

    static func wordErrorRate(hypothesis: String, reference: String) -> Double {
        let hyp = normalizedWords(hypothesis)
        let ref = normalizedWords(reference)
        guard !ref.isEmpty else { return hyp.isEmpty ? 0 : 1 }
        guard !hyp.isEmpty else { return 1 }   // every reference word deleted

        var previous = Array(0...hyp.count)
        var current = [Int](repeating: 0, count: hyp.count + 1)
        for i in 1...ref.count {
            current[0] = i
            for j in 1...hyp.count {
                if ref[i - 1] == hyp[j - 1] {
                    current[j] = previous[j - 1]
                } else {
                    current[j] = 1 + min(previous[j - 1], previous[j], current[j - 1])
                }
            }
            previous = current
        }
        return Double(previous[hyp.count]) / Double(ref.count)
    }

    private static func normalizedWords(_ text: String) -> [String] {
        let allowed = CharacterSet.alphanumerics.union(.whitespaces)
        let stripped = String(text.unicodeScalars.filter { allowed.contains($0) })
        return stripped.lowercased().split(separator: " ").map(String.init)
    }
}

// MARK: - Part B: does any config fix the short-utterance loss?

// A turn shorter than chunk + right context gets no forward pass: only `finish()` flushes a remainder, and the app never calls it.
extension VoiceCheck {

    static let shortUtteranceClipIDs: Set<String> = [
        "04-shortest", "08-barge-in", "15-yes", "16-no", "17-stop",
    ]

    static func runParakeetConfigSweep(fixtures: URL, clipIDs: [String]) async throws {
        let script = try Script.load(fixtures)
        let clips = script.clips.filter { clipIDs.isEmpty || clipIDs.contains($0.id) }

        let configs: [(label: String, config: SlidingWindowAsrConfig)] = [
            (
                "Q5-tuned (chunk=3.0 right=1.0, trigger=4.0s)",
                SlidingWindowAsrConfig(
                    chunkSeconds: 3.0, hypothesisChunkSeconds: 0.5,
                    leftContextSeconds: 1.0, rightContextSeconds: 1.0,
                    minContextForConfirmation: 2.0, confirmationThreshold: 0.85)
            ),
            (
                "moderate (chunk=1.5 right=0.5, trigger=2.0s)",
                SlidingWindowAsrConfig(
                    chunkSeconds: 1.5, hypothesisChunkSeconds: 0.5,
                    leftContextSeconds: 1.0, rightContextSeconds: 0.5,
                    minContextForConfirmation: 1.2, confirmationThreshold: 0.85)
            ),
            (
                "aggressive (chunk=0.5 right=0.2, trigger=0.7s)",
                SlidingWindowAsrConfig(
                    chunkSeconds: 0.5, hypothesisChunkSeconds: 0.25,
                    leftContextSeconds: 1.0, rightContextSeconds: 0.2,
                    minContextForConfirmation: 0.4, confirmationThreshold: 0.85)
            ),
            (
                "aggressive-lowconf (same window, thresh=0.5)",
                SlidingWindowAsrConfig(
                    chunkSeconds: 0.5, hypothesisChunkSeconds: 0.25,
                    leftContextSeconds: 1.0, rightContextSeconds: 0.2,
                    minContextForConfirmation: 0.4, confirmationThreshold: 0.5)
            ),
        ]

        var summaries: [(label: String, results: [ClipSpikeResult])] = []
        for (label, config) in configs {
            print("\n=== Parakeet sweep: \(label) ===")
            try config.validate()
            let manager = SlidingWindowAsrManager(config: config)
            let loadStart = Date()
            let models = try await AsrModels.downloadAndLoad()
            try await manager.loadModels(models)
            try await manager.startStreaming()
            print(String(format: "  loaded in %.1fs", Date().timeIntervalSince(loadStart)))

            var clipResults: [ClipSpikeResult] = []
            for clip in clips {
                try await manager.reset()
                var firstPartialMs: Int?
                var revisions = 0
                var previous = ""
                let sliceMs = 160
                for (i, slice) in try WavReader.slices(of: clip.url(in: fixtures), milliseconds: sliceMs).enumerated() {
                    guard let buffer = pcmBuffer(for: slice) else { continue }
                    await manager.streamAudio(buffer)
                    try? await Task.sleep(nanoseconds: UInt64(sliceMs) * 1_000_000)

                    let trimmed = await currentText(manager)
                    guard !trimmed.isEmpty else { continue }
                    let audioMs = (i + 1) * sliceMs
                    if firstPartialMs == nil { firstPartialMs = audioMs }
                    if !previous.isEmpty, !trimmed.hasPrefix(previous) { revisions += 1 }
                    previous = trimmed
                }

                var settled = previous
                var stableRounds = 0
                for _ in 0..<40 where stableRounds < 3 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    let now = await currentText(manager)
                    if now == settled {
                        stableRounds += 1
                    } else {
                        stableRounds = 0
                        settled = now
                        if firstPartialMs == nil, !now.isEmpty { firstPartialMs = 0 }
                        if !previous.isEmpty, !now.hasPrefix(previous) { revisions += 1 }
                        previous = now
                    }
                }

                clipResults.append(spikeResult(
                    clip: clip, onsetMs: nil, firstPartialMs: firstPartialMs,
                    revisions: revisions, finalText: settled))
            }
            printTable(clipResults)
            summaries.append((label: label, results: clipResults))
            await manager.cancel()
        }

        print("\n=== Short-clip rescue vs. whole-set WER cost ===")
        print("config                                              rescued  meanWER(n)")
        for (label, results) in summaries {
            let short = results.filter { shortUtteranceClipIDs.contains($0.clipID) }
            let rescued = short.filter { !$0.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let scored = results.compactMap(\.wordErrorRate)
            let meanWER = scored.isEmpty ? 0.0 : scored.reduce(0, +) / Double(scored.count)
            print(String(
                format: "%-52@ %d/%d    %.3f (n=%d)",
                label as NSString, rescued.count, short.count, meanWER, scored.count))
        }
    }

}

// MARK: - Part B: does padding rescue EOU?

extension VoiceCheck {

    /// EOU zero-pads a remainder, so short clips do get a forward pass; this tests whether extra silence makes the decoder emit.
    static func runEouPaddingExperiment(fixtures: URL, clipIDs: [String]) async throws {
        let script = try Script.load(fixtures)
        let allShort = script.clips.filter { shortUtteranceClipIDs.contains($0.id) }
        let clips = clipIDs.isEmpty ? allShort : allShort.filter { clipIDs.contains($0.id) }

        print("loading EOU 120M for padding experiment…")
        let eouManager = StreamingEouAsrManager(chunkSize: .ms160, eouDebounceMs: 1_280)
        let modelsRoot = MLModelConfigurationUtils.defaultModelsDirectory()
        try await ModelHub.download(.parakeetEou160, to: modelsRoot)
        let eouDir = modelsRoot.appendingPathComponent(Repo.parakeetEou160.folderName, isDirectory: true)
        try await eouManager.loadModels(from: eouDir)

        struct PadVariant { let label: String; let leadingSec: Double; let trailingSec: Double }
        let variants: [PadVariant] = [
            PadVariant(label: "no extra padding (baseline)", leadingSec: 0, trailingSec: 0),
            PadVariant(label: "+500ms leading silence", leadingSec: 0.5, trailingSec: 0),
            PadVariant(label: "+1000ms leading silence", leadingSec: 1.0, trailingSec: 0),
            PadVariant(label: "+500ms trailing silence", leadingSec: 0, trailingSec: 0.5),
            PadVariant(label: "+1000ms trailing silence", leadingSec: 0, trailingSec: 1.0),
            PadVariant(label: "+500ms leading AND trailing", leadingSec: 0.5, trailingSec: 0.5),
        ]

        print("\nclip                lang   variant                                text")
        for clip in clips {
            let samples = try WavReader.samples(of: clip.url(in: fixtures))
            for variant in variants {
                await eouManager.reset()
                if variant.leadingSec > 0 { await eouManager.injectSilence(variant.leadingSec) }
                let buffer = pcmBuffer(for: CapturedAudio(samples: samples, sampleRate: 16_000))
                if let buffer { _ = try? await eouManager.process(audioBuffer: buffer) }
                if variant.trailingSec > 0 { await eouManager.injectSilence(variant.trailingSec) }
                let final = ((try? await eouManager.finish()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let wer = wordErrorRate(hypothesis: final, reference: clip.text)
                print(String(
                    format: "%-19@ %-6@ %-42@ %.2f  \"%@\"",
                    clip.id as NSString, clip.language as NSString, variant.label as NSString,
                    wer, final as NSString))
            }
        }
    }
}
