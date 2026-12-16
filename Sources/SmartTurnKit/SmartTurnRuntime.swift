import Base
import Runtime
import Perceive
import Foundation
import OnnxRuntimeBindings

public protocol SmartTurnDetectorRuntime: Sendable {
    /// P(speaker finished) for a 16 kHz mono window up to 8 s; `nil` abstains and falls through to the silence rule.
    func completeness(_ window: [Float]) async throws -> Float?

    /// Per-call milliseconds, split by stage.
    var lastTiming: SmartTurnTiming { get async }
}

public struct SmartTurnTiming: Sendable {
    public var melMilliseconds: Double = 0
    public var inferenceMilliseconds: Double = 0
    public var totalMilliseconds: Double { melMilliseconds + inferenceMilliseconds }

    public init(melMilliseconds: Double = 0, inferenceMilliseconds: Double = 0) {
        self.melMilliseconds = melMilliseconds
        self.inferenceMilliseconds = inferenceMilliseconds
    }
}

public enum SmartTurnRuntimeFactory {
    /// CPU EP only: CoreML splits this graph into 44 partitions and runs ~5× slower.
    public static func make(modelPath: URL) throws -> SmartTurnDetectorRuntime {
        guard FileManager.default.fileExists(atPath: modelPath.path) else {
            throw SmartTurnUnavailable(modelPath: modelPath, reason: "no file at that path")
        }
        return try SmartTurnONNXRuntime(modelPath: modelPath)
    }
}

/// An actor because `ORTSession` is not documented thread-safe.
public actor SmartTurnONNXRuntime: SmartTurnDetectorRuntime {
    private let environment: ORTEnv
    private let session: ORTSession
    private let extractor = LogMelSpectrogram()
    private var timing = SmartTurnTiming()

    /// `nonisolated` so callers in other modules can read it; a cross-module actor `let` is otherwise isolated.
    public nonisolated let loadMilliseconds: Double

    public init(modelPath: URL) throws {
        let started = Date()
        environment = try ORTEnv(loggingLevel: .warning)
        let options = try ORTSessionOptions()
        // Four threads: with cold caches four threads run about twice as fast as one.
        try options.setIntraOpNumThreads(4)
        session = try ORTSession(
            env: environment, modelPath: modelPath.path, sessionOptions: options)
        loadMilliseconds = Date().timeIntervalSince(started) * 1000
    }

    public var lastTiming: SmartTurnTiming { timing }

    /// The first `session.run` costs ~140 ms (deferred arena allocation); warming it keeps that off the first turn.
    public func warmUp() async {
        _ = try? await completeness([Float](repeating: 0, count: LogMelSpectrogram.windowSamples))
        timing = SmartTurnTiming()
    }

    /// Returns `nil` under half a second, where the input is mostly zero padding.
    public func completeness(_ window: [Float]) async throws -> Float? {
        guard window.count >= 8_000 else { return nil }

        let melStarted = Date()
        let features = extractor.features(from: window)
        let melMilliseconds = Date().timeIntervalSince(melStarted) * 1000

        let inferenceStarted = Date()
        let input = try features.withUnsafeBufferPointer { buffer -> ORTValue in
            let data = NSMutableData(
                bytes: buffer.baseAddress!, length: buffer.count * MemoryLayout<Float>.size)
            return try ORTValue(
                tensorData: data,
                elementType: .float,
                shape: [
                    1,
                    NSNumber(value: LogMelSpectrogram.melBins),
                    NSNumber(value: LogMelSpectrogram.frames),
                ])
        }
        let outputs = try session.run(
            withInputs: ["input_features": input],
            outputNames: ["logits"],
            runOptions: nil)
        guard let logits = outputs["logits"] else { return nil }
        let raw = try logits.tensorData() as Data
        guard raw.count >= MemoryLayout<Float>.size else { return nil }
        let probability = raw.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        let inferenceMilliseconds = Date().timeIntervalSince(inferenceStarted) * 1000

        timing = SmartTurnTiming(
            melMilliseconds: melMilliseconds, inferenceMilliseconds: inferenceMilliseconds)

        // The graph ends in Sigmoid, so this is already a probability; a second sigmoid collapses scores to [0.5, 0.73].
        guard probability >= 0, probability <= 1 else { return nil }
        return probability
    }
}

public struct SmartTurnUnavailable: LocalizedError, CustomStringConvertible {
    public let modelPath: URL
    public let reason: String

    public init(modelPath: URL, reason: String) {
        self.modelPath = modelPath
        self.reason = reason
    }

    public var description: String {
        """
        --smart-turn could not load a model (\(reason)): \(modelPath.path)

        Canvas.app ships the model. In a checkout, run scripts/fetch-assets.sh: it puts
        the 8.3 MB int8 graph, BSD-2-Clause, pinned and checksummed, at
        Models/smart-turn-v3.2-cpu.onnx. Point --smart-turn at that file.

        Run without --smart-turn and the silence clock is shown on its own, exactly as before.
        """
    }

    /// Needed because `localizedDescription` ignores `CustomStringConvertible`.
    public var errorDescription: String? {
        "Smart Turn could not load a model (\(reason)): \(modelPath.path)"
    }
}
