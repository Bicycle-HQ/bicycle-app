import Base
import Runtime
import Perceive
import FluidAudio
import Foundation

/// One signal only: raw `probability >= threshold` per chunk, the value the 900 ms silence threshold and onset debounce were calibrated on. FluidAudio's `triggered` pads segments and does not re-fire after our own reset.
/// An actor so `classify`'s read-await-write of `state` is atomic.
actor LiveSileroVAD: SilenceProposing {
    private let traceAdapterID = UUID().uuidString
    private let manager: VadManager
    private let segmentationConfig: VadSegmentationConfig
    private let threshold: Float
    private var state: VadStreamState = .initial()

    /// Uses FluidAudio's default model cache; must not download when the model is present.
    static func load() async throws -> LiveSileroVAD {
        let manager = try await VadManager()
        let threshold = await manager.currentConfig.defaultThreshold
        return LiveSileroVAD(manager: manager, threshold: threshold)
    }

    private init(manager: VadManager, threshold: Float) {
        self.manager = manager
        self.threshold = threshold
        // Inert: the segmentation config only shapes `triggered`/`event`, never `probability` or the model state this type uses.
        self.segmentationConfig = .default
    }

    /// Chunks must be at most `MicrophoneCapture.continuousChunkSamples` (256 ms): longer chunks are silently truncated.
    func classify(_ audio: CapturedAudio) async throws -> Bool {
        let traceID = ModelTrace.start(component: "vad.silero", input: [
            "model": "silero-vad-unified-256ms-v6.2.1", "adapter_id": traceAdapterID,
            "sample_count": audio.samples.count, "sample_rate": audio.sampleRate,
            "duration_seconds": audio.sampleRate > 0 ? Double(audio.samples.count) / audio.sampleRate : 0,
            "threshold": threshold,
        ])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            let result = try await manager.processStreamingChunk(audio.samples, state: state, config: segmentationConfig)
            state = result.state
            let active = result.probability >= threshold
            ModelTrace.event(traceID, stage: "output", data: [
                "probability": result.probability, "voice_active": active,
            ])
            return active
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    nonisolated func isSilent(_ trailing: TrailingAudio) -> Bool {
        if case .silence = trailing { return true }
        return false
    }
}
