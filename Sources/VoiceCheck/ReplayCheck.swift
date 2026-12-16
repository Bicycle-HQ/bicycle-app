import AVFoundation
import Base
import FluidAudio
import Foundation

// Does `StreamingEouAsrManager` decode audio re-fed after `reset()`, as the barge-in replay does?
extension VoiceCheck {
    static func runReplayCheck(fixture: String) async throws {
        let url = URL(fileURLWithPath: fixture)
        let chunks = try WavReader.slices(of: url, milliseconds: 256)
        print("replaycheck — \(url.lastPathComponent), \(chunks.count) chunks of 256ms\n")

        // Cut one chunk after the first non-empty partial, where the real gate cuts.
        let scout = try await {
            let manager = StreamingEouAsrManager(chunkSize: .ms160, eouDebounceMs: 1_280)
            let modelsRoot = MLModelConfigurationUtils.defaultModelsDirectory()
            try await ModelHub.download(.parakeetEou160, to: modelsRoot)
            let dir = modelsRoot.appendingPathComponent(Repo.parakeetEou160.folderName, isDirectory: true)
            try await manager.loadModels(from: dir)
            return manager
        }()
        var firstWords = -1
        for (index, chunk) in chunks.enumerated() {
            if let buffer = ASRAudio.pcmBuffer(for: chunk) {
                _ = try await scout.process(audioBuffer: buffer)
            }
            let partial = await scout.getPartialTranscript()
            if !partial.trimmingCharacters(in: .whitespaces).isEmpty {
                firstWords = index
                print("gate point: first non-empty partial \"\(partial)\" at chunk \(index)")
                break
            }
        }
        guard firstWords >= 0 else {
            print("fixture produced no partial at all — pick another"); return
        }
        let cut = min(chunks.count - 2, firstWords + 1)
        let preRoll = 3
        let preservedStart = max(0, cut - preRoll)
        print("cut at chunk \(cut) of \(chunks.count); preserved window [\(preservedStart)..<\(cut)]\n")

        func freshManager() async throws -> StreamingEouAsrManager {
            let manager = StreamingEouAsrManager(chunkSize: .ms160, eouDebounceMs: 1_280)
            // VoiceCheck cannot import CanvasMac's `SpeechModelManager`.
            let modelsRoot = MLModelConfigurationUtils.defaultModelsDirectory()
            try await ModelHub.download(.parakeetEou160, to: modelsRoot)
            let dir = modelsRoot.appendingPathComponent(Repo.parakeetEou160.folderName, isDirectory: true)
            try await manager.loadModels(from: dir)
            return manager
        }

        func feed(_ manager: StreamingEouAsrManager, _ slice: ArraySlice<CapturedAudio>) async throws {
            for chunk in slice {
                guard let buffer = ASRAudio.pcmBuffer(for: chunk) else { continue }
                _ = try await manager.process(audioBuffer: buffer)
            }
        }

        let control = try await freshManager()
        try await feed(control, chunks[...])
        let controlPartial = await control.getPartialTranscript()
        let controlFinal = try await control.finish()
        print("A control   partial=\"\(controlPartial)\"")
        print("A control   final  =\"\(controlFinal)\"\n")

        let replayed = try await freshManager()
        try await feed(replayed, chunks[..<cut])
        let beforeReset = await replayed.getPartialTranscript()
        print("B replay    partial before reset =\"\(beforeReset)\"")
        await replayed.reset()
        try await feed(replayed, chunks[preservedStart..<cut])
        let afterReplay = await replayed.getPartialTranscript()
        print("B replay    partial after replay =\"\(afterReplay)\"")
        try await feed(replayed, chunks[cut...])
        let replayFinal = try await replayed.finish()
        print("B replay    final  =\"\(replayFinal)\"\n")

        let dropped = try await freshManager()
        try await feed(dropped, chunks[..<cut])
        await dropped.reset()
        try await feed(dropped, chunks[cut...])
        let droppedFinal = try await dropped.finish()
        print("C no-replay final  =\"\(droppedFinal)\"\n")

        // D: post-cut audio into a never-used manager; tells reset() damage from a silent tail.
        let virgin = try await freshManager()
        try await feed(virgin, chunks[cut...])
        let virginFinal = try await virgin.finish()
        print("D virgin-tail  final =\"\(virginFinal)\"")

        let window = try await freshManager()
        try await feed(window, chunks[preservedStart..<cut])
        let windowFinal = try await window.finish()
        print("E preserved-window-only final =\"\(windowFinal)\"")

        // F: like C but through finish(), which normal turn boundaries call.
        let finished = try await freshManager()
        try await feed(finished, chunks[..<cut])
        _ = try await finished.finish()
        try await feed(finished, chunks[cut...])
        let finishedFinal = try await finished.finish()
        print("F finish-then-continue final =\"\(finishedFinal)\"")
    }
}

/// Mirrors `ASRAudioBuffer`, which an executable target cannot import.
enum ASRAudio {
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
