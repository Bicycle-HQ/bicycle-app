import Base
import Runtime
import Perceive
import Foundation
import SmartTurnKit

/// Silero classifies every chunk; Smart Turn v3 is asked only after Silero proposes an endpoint. `VADProcessor` owns timing.
actor SmartTurnVoiceActivity: VoiceActivityClassifying, TurnConfirming {
    /// Smart Turn v3 takes at most eight seconds of 16 kHz mono audio.
    private static let windowSamples = 8 * 16_000
    private let silero: LiveSileroVAD
    private let smartTurn: any SmartTurnDetectorRuntime

    init(silero: LiveSileroVAD, smartTurn: any SmartTurnDetectorRuntime) {
        self.silero = silero
        self.smartTurn = smartTurn
    }

    static func load(modelPath: URL) async throws -> SmartTurnVoiceActivity {
        let silero = try await LiveSileroVAD.load()
        let runtime = try SmartTurnRuntimeFactory.make(modelPath: modelPath)
        if let onnx = runtime as? SmartTurnONNXRuntime {
            await onnx.warmUp()
            FileHandle.standardError.write(Data(
                String(format: "[canvas voice] Smart Turn v3 loaded in %.0f ms — ONNX Runtime, CPU EP\n",
                       onnx.loadMilliseconds).utf8))
        }
        return SmartTurnVoiceActivity(silero: silero, smartTurn: runtime)
    }

    func classify(_ audio: CapturedAudio) async throws -> Bool {
        try await silero.classify(audio)
    }

    /// `nil` means the model cannot safely judge this input; reported as a visible Tier-3 fallback.
    func speakerHasFinished(_ audio: CapturedAudio) async -> Bool? {
        await completionScore(audio).map { $0 >= 0.5 }
    }

    /// Lets `TieredTurnDetector` make an uncertain score wait for longer silence.
    func completionScore(_ audio: CapturedAudio) async -> Double? {
        let traceID = ModelTrace.start(component: "turn.smart-turn-v3", input: [
            "sample_count": audio.samples.count, "sample_rate": audio.sampleRate,
            "window_sample_count": min(audio.samples.count, Self.windowSamples),
            "duration_seconds": audio.sampleRate > 0 ? Double(audio.samples.count) / audio.sampleRate : 0,
            "threshold": 0.5,
        ])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        guard audio.sampleRate == 16_000 else {
            ModelTrace.event(traceID, stage: "output", data: ["abstained": true, "reason": "unsupported_sample_rate"])
            return nil
        }
        let samples = Array(audio.samples.suffix(Self.windowSamples))
        guard !samples.isEmpty else {
            ModelTrace.event(traceID, stage: "output", data: ["abstained": true, "reason": "empty_audio"])
            return nil
        }
        do {
            guard let score = try await smartTurn.completeness(samples) else {
                ModelTrace.event(traceID, stage: "output", data: ["abstained": true, "reason": "no_score"])
                report("Smart Turn abstained — no score")
                return nil
            }
            let finished = score >= 0.5
            ModelTrace.event(traceID, stage: "output", data: ["score": score, "finished": finished])
            report(String(format: "Smart Turn %.2f — %@", score, finished ? "finished" : "holding"))
            return Double(score)
        } catch {
            traceError = String(describing: error)
            ModelTrace.event(traceID, stage: "output", data: ["abstained": true, "reason": "inference_error"])
            return nil
        }
    }

    private func report(_ message: String) {
        guard ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" else { return }
        FileHandle.standardError.write(Data("[canvas smart-turn] \(message)\n".utf8))
    }
}
