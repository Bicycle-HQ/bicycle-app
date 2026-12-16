import Foundation
import Base
import Runtime
import Perceive
import CLocalVQE

/// Joint model is v1.2, not v1.3: v1.3 took 12.3-37 ms per 16 ms hop on an 8 GB M1. CPU only, so it
/// never queues behind the ANE. `NSLock`, not an actor: no await on the audio path.
public final class LocalVQEEchoCanceller: EchoCancelling, @unchecked Sendable {

    public enum Model: Sendable, Equatable, CaseIterable {
        case echoOnly
        case echoAndNoiseSuppression

        public var fileName: String {
            switch self {
            case .echoOnly: "localvqe-v1.4-aec-200K-f32.gguf"
            case .echoAndNoiseSuppression: "localvqe-v1.2-1.3M-f32.gguf"
            }
        }

        public var logName: String {
            switch self {
            case .echoOnly: "aec-v1.4"
            case .echoAndNoiseSuppression: "aec+noise-v1.2"
            }
        }
    }

    /// -50 dBFS, not the header's -45: above the residual (-60 to -80) with more room for a quiet voice.
    public static let noiseGateThresholdDBFS: Float = -50

    public let model: Model

    public static let hopBudgetMs: Double = 16

    public static let modelFileName = Model.echoOnly.fileName

    public static func modelFileName(for model: Model) -> String { model.fileName }

    public static func modelURL(for model: Model = .echoOnly) -> URL? {
        let fileName = model.fileName
        let candidates = [
            Bundle.main.resourceURL?.appending(path: "Models/\(fileName)"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appending(path: "Models/\(fileName)"),
        ]
        return candidates.compactMap { $0 }.first {
            FileManager.default.isReadableFile(atPath: $0.path)
        }
    }

    public enum LoadError: LocalizedError {
        case modelMissing(String)
        case contextFailed(String)

        public var errorDescription: String? {
            switch self {
            case let .modelMissing(fileName):
                return "The LocalVQE echo-cancellation model is missing from "
                    + "Models/\(fileName). Run scripts/build-localvqe.sh."
            case let .contextFailed(detail):
                return "LocalVQE could not load its model: \(detail)"
            }
        }
    }

    private let ctx: localvqe_ctx_t
    private let lock = NSLock()
    private let hop: Int
    private var timedHops = 0
    private var timedTotalNanos: UInt64 = 0
    private var timedMaxNanos: UInt64 = 0

    /// Throws instead of falling back, so a caller picks Apple's canceller explicitly.
    public init(
        model: Model = .echoOnly,
        modelURL: URL? = nil,
        threads: Int32 = 2
    ) throws {
        guard let modelURL = modelURL ?? LocalVQEEchoCanceller.modelURL(for: model) else {
            throw LoadError.modelMissing(model.fileName)
        }

        let opts = localvqe_options_new()
        defer { localvqe_options_free(opts) }
        _ = modelURL.path.withCString { localvqe_options_set_model_path(opts, $0) }
        _ = "CPU".withCString { localvqe_options_set_backend(opts, $0) }
        // Two threads: fastest for v1.2 on an 8 GB M1 (7.7 ms on one, 4.4 on two, 5.9 on four).
        _ = localvqe_options_set_threads(opts, threads)

        let created = localvqe_new_with_options(opts)
        guard created != 0 else {
            throw LoadError.contextFailed("localvqe_new_with_options returned 0 for \(modelURL.path)")
        }
        ctx = created
        hop = Int(localvqe_hop_length(ctx))
        self.model = model
    }

    @discardableResult
    public func setNoiseGate(enabled: Bool, thresholdDBFS: Float) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return localvqe_set_noise_gate(ctx, enabled ? 1 : 0, thresholdDBFS)
    }

    public func takeTiming() -> (hops: Int, meanMs: Double, maxMs: Double) {
        lock.lock()
        defer { lock.unlock() }
        let result = (
            hops: timedHops,
            meanMs: timedHops == 0 ? 0 : Double(timedTotalNanos) / Double(timedHops) / 1e6,
            maxMs: Double(timedMaxNanos) / 1e6
        )
        timedHops = 0
        timedTotalNanos = 0
        timedMaxNanos = 0
        return result
    }

    deinit { localvqe_free(ctx) }

    public var hopSamples: Int { hop }

    /// A mismatched or short pair passes through untouched: a moment of echo is better than a crash.
    public func process(near: [Float], far: [Float]) -> [Float] {
        guard near.count == far.count, near.count >= hop, near.count % hop == 0 else { return near }
        var out = [Float](repeating: 0, count: near.count)

        lock.lock()
        defer { lock.unlock() }
        var failed = false
        near.withUnsafeBufferPointer { nearBuf in
            far.withUnsafeBufferPointer { farBuf in
                out.withUnsafeMutableBufferPointer { outBuf in
                    for start in stride(from: 0, to: nearBuf.count, by: hop) {
                        let began = DispatchTime.now().uptimeNanoseconds
                        let rc = localvqe_process_frame_f32(
                            ctx,
                            nearBuf.baseAddress! + start,
                            farBuf.baseAddress! + start,
                            Int32(hop),
                            outBuf.baseAddress! + start
                        )
                        let spent = DispatchTime.now().uptimeNanoseconds &- began
                        timedHops += 1
                        timedTotalNanos &+= spent
                        timedMaxNanos = max(timedMaxNanos, spent)
                        if rc != 0 { failed = true; break }
                    }
                }
            }
        }
        return failed ? near : out
    }

    /// The app does not call this between replies: resetting restarts the ~3.5 s delay convergence.
    public func reset() {
        lock.lock()
        localvqe_reset(ctx)
        lock.unlock()
    }
}
