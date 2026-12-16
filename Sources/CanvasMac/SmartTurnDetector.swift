import Base
import Runtime
import Perceive
import CoreML
import Foundation

/// Lives here, not in CanvasCore, because it needs CoreML.
/// Always returns nil for now: no converted model exists, and the Whisper log-mel input ([1, 80, 800]) is not implemented.
public final class SmartTurnDetector: TurnConfirming, @unchecked Sendable {
    private let lock = NSLock()
    private let modelURL: URL
    private var model: MLModel?
    private var attemptedLoad = false

    /// Own folder, not FluidAudio's cache, to avoid colliding with `ModelHub`'s layout.
    public static var defaultModelURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return support
            .appendingPathComponent("Canvas", isDirectory: true)
            .appendingPathComponent("SmartTurn", isDirectory: true)
            .appendingPathComponent("SmartTurnV3.mlmodelc", isDirectory: true)
    }

    public init(modelURL: URL = SmartTurnDetector.defaultModelURL) {
        self.modelURL = modelURL
    }

    public func speakerHasFinished(_ audio: CapturedAudio) async -> Bool? {
        let traceID = ModelTrace.start(component: "turn.smart-turn-coreml", input: [
            "sample_count": audio.samples.count, "sample_rate": audio.sampleRate,
            "model_artifact": modelURL.path,
        ])
        defer { ModelTrace.finish(traceID) }
        guard loadModelIfAvailable() != nil else {
            ModelTrace.event(traceID, stage: "output", data: ["abstained": true, "reason": "model_unavailable"])
            return nil
        }
        ModelTrace.event(traceID, stage: "output", data: ["abstained": true, "reason": "feature_extraction_unimplemented"])

        // Feature extraction is not implemented; abstain rather than guess.
        return nil
    }

    /// Loads at most once; a missing model is not retried every turn.
    private func loadModelIfAvailable() -> MLModel? {
        lock.lock()
        defer { lock.unlock() }

        if let model { return model }
        guard !attemptedLoad else { return nil }
        attemptedLoad = true

        guard FileManager.default.fileExists(atPath: modelURL.path) else { return nil }
        guard let loaded = try? MLModel(contentsOf: modelURL) else { return nil }

        model = loaded
        return loaded
    }
}
