import Foundation
import OnnxRuntimeBindings

/// CPU EP only: the recogniser and PocketTTS hold the Neural Engine. `@unchecked Sendable` because `ORTSession.run` is thread-safe.
public final class VoxLockModels: @unchecked Sendable {
    public static let enrollFileName = "voxlock-v2-enroll.onnx"
    /// Needs the `com.microsoft` DynamicQuantizeLSTM contrib op, which onnxruntime 1.24.2's Swift binary includes.
    public static let chunkFileName = "voxlock-v2-chunk-int8.onnx"
    public static let precision = "chunk int8, enrol fp32"

    /// The enrol graph's input shape is static.
    public static let sampleCount = 48_000
    public static let stateShape: [NSNumber] = [6, 32, 256]
    static let stateFloats = 6 * 32 * 256

    public let threads: Int
    public let loadMilliseconds: Double

    private let environment: ORTEnv
    private let enrollSession: ORTSession
    private let chunkSession: ORTSession

    public static func modelURL(_ fileName: String) -> URL? {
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

        public var errorDescription: String? {
            switch self {
            case let .modelMissing(fileName):
                return "the voice isolation model is missing from Models/\(fileName); "
                    + "run scripts/fetch-assets.sh"
            }
        }
    }

    public struct RunError: LocalizedError {
        public let detail: String
        public var errorDescription: String? { "voice isolation run failed: \(detail)" }
    }

    /// Throws rather than falling back, so the caller decides what runs instead.
    public init(threads: Int, enrollURL: URL? = nil, chunkURL: URL? = nil) throws {
        let started = DispatchTime.now().uptimeNanoseconds
        guard let enrollURL = enrollURL ?? Self.modelURL(Self.enrollFileName) else {
            throw LoadError.modelMissing(Self.enrollFileName)
        }
        guard let chunkURL = chunkURL ?? Self.modelURL(Self.chunkFileName) else {
            throw LoadError.modelMissing(Self.chunkFileName)
        }
        environment = try ORTEnv(loggingLevel: .warning)
        let options = try ORTSessionOptions()
        try options.setIntraOpNumThreads(Int32(threads))
        // Worker threads sleep between runs instead of spinning on cores the recogniser and LocalVQE need.
        if threads != 1 {
            try options.addConfigEntry(withKey: "session.intra_op.allow_spinning", value: "0")
        }
        enrollSession = try ORTSession(env: environment, modelPath: enrollURL.path, sessionOptions: options)
        chunkSession = try ORTSession(env: environment, modelPath: chunkURL.path, sessionOptions: options)
        self.threads = threads
        loadMilliseconds = Double(DispatchTime.now().uptimeNanoseconds &- started) / 1e6
    }

    public func enroll(_ sample: [Float]) throws -> VoxLockVoice {
        guard sample.count == Self.sampleCount else {
            throw RunError(detail: "enrol needs \(Self.sampleCount) samples, got \(sample.count)")
        }
        let input = try Self.tensor(sample, shape: [1, NSNumber(value: Self.sampleCount)])
        let outputs = try enrollSession.run(
            withInputs: ["enroll": input], outputNames: ["enroll_n", "k", "v"], runOptions: nil)
        guard let enrollN = outputs["enroll_n"], let k = outputs["k"], let v = outputs["v"] else {
            throw RunError(detail: "enrol returned no conditioning tensors")
        }
        return VoxLockVoice(enrollN: enrollN, k: k, v: v)
    }

    static func zeroState() throws -> ORTValue {
        let data = NSMutableData(length: stateFloats * MemoryLayout<Float>.size)!
        return try ORTValue(tensorData: data, elementType: .float, shape: stateShape)
    }

    /// `wav` must hold `(frames - 1) * 128 + 512` samples.
    func runChunk(
        _ wav: UnsafeBufferPointer<Float>,
        frames: Int,
        voice: VoxLockVoice,
        h: ORTValue,
        c: ORTValue
    ) throws -> (frames: [Float], h: ORTValue, c: ORTValue) {
        let input = try Self.tensor(wav, shape: [1, NSNumber(value: wav.count)])
        let outputs = try chunkSession.run(
            withInputs: [
                "wav": input,
                "enroll_n": voice.enrollN,
                "k": voice.k,
                "v": voice.v,
                "h": h,
                "c": c,
            ],
            outputNames: ["frames", "h_out", "c_out"],
            runOptions: nil)
        guard let framesValue = outputs["frames"], let hOut = outputs["h_out"], let cOut = outputs["c_out"] else {
            throw RunError(detail: "chunk run returned no frames or state")
        }
        let raw = try framesValue.tensorData() as Data
        let expected = frames * 512
        guard raw.count >= expected * MemoryLayout<Float>.size else {
            throw RunError(detail: "chunk run returned \(raw.count) bytes for \(frames) frames")
        }
        let out = raw.withUnsafeBytes { bytes in
            Array(bytes.bindMemory(to: Float.self).prefix(expected))
        }
        return (out, hOut, cOut)
    }

    private static func tensor(_ samples: [Float], shape: [NSNumber]) throws -> ORTValue {
        try samples.withUnsafeBufferPointer { try tensor($0, shape: shape) }
    }

    private static func tensor(_ samples: UnsafeBufferPointer<Float>, shape: [NSNumber]) throws -> ORTValue {
        let data = NSMutableData(
            bytes: samples.baseAddress!, length: samples.count * MemoryLayout<Float>.size)
        return try ORTValue(tensorData: data, elementType: .float, shape: shape)
    }
}

public struct VoxLockVoice: @unchecked Sendable {
    let enrollN: ORTValue
    let k: ORTValue
    let v: ORTValue
}
