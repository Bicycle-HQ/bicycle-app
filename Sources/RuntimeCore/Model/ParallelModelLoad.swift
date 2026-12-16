import Foundation

public enum ModelLoadStage: Sendable, CaseIterable {
    case turnDetector
    case recogniser
    case synthesis
}

/// Runs the three loads at once. A failure surfaces only after siblings unwind: CoreML ignores
/// cancellation mid-compile.
public enum ParallelModelLoad {

    /// `onReady` fires on the finishing task; nothing here serializes the calls.
    @discardableResult
    public static func load<Detector: Sendable, Recogniser: Sendable, Synthesis: Sendable>(
        turnDetector: @Sendable @escaping () async throws -> Detector,
        recogniser: @Sendable @escaping () async throws -> Recogniser,
        synthesis: @Sendable @escaping () async throws -> Synthesis,
        onReady: @Sendable @escaping (ModelLoadStage) async -> Void = { _ in }
    ) async throws -> (Detector, Recogniser, Synthesis) {
        async let detector = reporting(.turnDetector, onReady: onReady, load: turnDetector)
        async let transcription = reporting(.recogniser, onReady: onReady, load: recogniser)
        async let speech = reporting(.synthesis, onReady: onReady, load: synthesis)
        // Awaited in the old serial order so the reported error matches it when several fail.
        return try await (detector, transcription, speech)
    }

    /// Reported inside the child so each line says when that load actually landed.
    private static func reporting<Value: Sendable>(
        _ stage: ModelLoadStage,
        onReady: @Sendable (ModelLoadStage) async -> Void,
        load: @Sendable () async throws -> Value
    ) async throws -> Value {
        let value = try await load()
        await onReady(stage)
        return value
    }
}
