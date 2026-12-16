import Base
import KnowledgeBase
import Foundation
import OnnxRuntimeBindings
import Tokenizers

/// Int8 export: faster on M1 with equal retrieval quality. Serializes its own calls: `ORTSession`
/// is not documented thread-safe.
public final class GraniteEmbedder: BoardTextEmbedding, @unchecked Sendable {
    public enum Provider: String, Sendable, CustomStringConvertible {
        case cpu
        /// Not used by the app: failed to run or load on M1 with the fp32 graph; kept for the gated check.
        case coreML

        public var description: String { rawValue }
    }

    public static let spec = LocalModelSpec(
        id: "granite-embedding-97m-multilingual-r2",
        displayName: "Granite Embedding",
        repository: "onnx-community/granite-embedding-97m-multilingual-r2-ONNX",
        revision: "536a9f241cb3f02a9c5995a1e708c784bd274859",
        files: [modelFile, "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json",
                "config.json"],
        // The int8 model is 98 MB, the tokenizer 25 MB.
        approximateBytes: 124_000_000)

    static let modelFile = "onnx/model_int8.onnx"

    public static let dimension = 384
    public static let maxTokens = 512
    static let clsToken = 179_934
    static let sepToken = 179_938
    static let padToken = 179_935
    /// Sorted by length so short chunks are not padded to the longest in the batch.
    static let runBatch = 8

    public let files: LocalModelFiles
    public let provider: Provider
    /// Excludes the execution provider: both produce the same vectors.
    public let revision: String

    private let lock = NSLock()
    private var loaded: (tokenizer: any Tokenizer, environment: ORTEnv, session: ORTSession)?
    private var failedLoad = false

    public init(directory: URL? = nil, provider: Provider = .cpu) {
        files = LocalModelFiles(spec: Self.spec, directory: directory)
        self.provider = provider
        revision = "granite-97m-multilingual-r2-int8-\(Self.spec.revision.prefix(12))-cls"
    }

    public var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return loaded != nil
    }

    @discardableResult
    public func prepare() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return loadLocked() != nil
    }

    public func vector(for text: String) throws -> [Float]? {
        try vectors(for: [text]).first ?? nil
    }

    /// No prefix: the model card gives queries an empty prompt.
    public func queryVector(for text: String) throws -> [Float]? {
        try vector(for: Self.queryText(text))
    }

    static func queryText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func vectors(for texts: [String]) throws -> [[Float]?] {
        let requested = ContinuousClock.now
        lock.lock(); defer { lock.unlock() }
        BoardRetrievalProbe.current?.addWait(ContinuousClock.now - requested)
        guard let model = loadLocked() else { return texts.map { _ in nil } }
        var out = [[Float]?](repeating: nil, count: texts.count)
        let tokenized = texts.enumerated().compactMap { index, text -> (Int, [Int])? in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (index, Self.truncated(model.tokenizer.encode(text: trimmed)))
        }.sorted { $0.1.count < $1.1.count }
        for start in stride(from: 0, to: tokenized.count, by: Self.runBatch) {
            let group = Array(tokenized[start..<min(start + Self.runBatch, tokenized.count)])
            let rows = try Self.run(model.session, group.map(\.1))
            for ((index, _), row) in zip(group, rows) { out[index] = BoardVectorMath.normalized(row) }
        }
        return out
    }

    /// Times the tokenizer and model apart so the log shows which was the cold cost.
    public func warmUp(phrase: String) throws -> BoardEmbeddingWarmUp {
        lock.lock(); defer { lock.unlock() }
        guard let model = loadLocked() else { return BoardEmbeddingWarmUp(tokenize: nil, model: .zero) }
        let clock = ContinuousClock()
        var mark = clock.now
        let ids = Self.truncated(model.tokenizer.encode(text: Self.queryText(phrase)))
        let tokenize = clock.now - mark
        mark = clock.now
        _ = try Self.run(model.session, [ids])
        return BoardEmbeddingWarmUp(tokenize: tokenize, model: clock.now - mark)
    }

    func tokenIDs(_ texts: [String]) throws -> [[Int]] {
        lock.lock(); defer { lock.unlock() }
        guard let model = loadLocked() else { return [] }
        return texts.map { Self.truncated(model.tokenizer.encode(text: $0)) }
    }

    /// Keeps the closing token.
    static func truncated(_ ids: [Int]) -> [Int] {
        guard ids.count > maxTokens else { return ids }
        return Array(ids.prefix(maxTokens - 1)) + [ids.last ?? sepToken]
    }

    static func padded(_ rows: [[Int]]) -> (ids: [Int], mask: [Int], length: Int) {
        let length = rows.map(\.count).max() ?? 0
        var ids: [Int] = []
        var mask: [Int] = []
        ids.reserveCapacity(rows.count * length)
        mask.reserveCapacity(rows.count * length)
        for row in rows {
            ids += row + [Int](repeating: padToken, count: length - row.count)
            mask += [Int](repeating: 1, count: row.count) + [Int](repeating: 0, count: length - row.count)
        }
        return (ids, mask, length)
    }

    private static func run(_ session: ORTSession, _ rows: [[Int]]) throws -> [[Float]] {
        let batch = padded(rows)
        let shape = [NSNumber(value: rows.count), NSNumber(value: batch.length)]
        let ids = try tensor(batch.ids.map(Int64.init), shape: shape)
        let mask = try tensor(batch.mask.map(Int64.init), shape: shape)
        let outputs = try session.run(withInputs: ["input_ids": ids, "attention_mask": mask],
                                      outputNames: ["last_hidden_state"], runOptions: nil)
        guard let hidden = outputs["last_hidden_state"] else { return [] }
        let data = try hidden.tensorData() as Data
        return data.withUnsafeBytes { raw -> [[Float]] in
            let floats = raw.bindMemory(to: Float.self)
            let stride = batch.length * dimension
            return (0..<rows.count).map { row in
                Array(floats[(row * stride)..<(row * stride + dimension)])
            }
        }
    }

    private static func tensor(_ values: [Int64], shape: [NSNumber]) throws -> ORTValue {
        let data = values.withUnsafeBufferPointer { NSMutableData(bytes: $0.baseAddress!, length: $0.count * 8) }
        return try ORTValue(tensorData: data, elementType: .int64, shape: shape)
    }

    private func loadLocked() -> (tokenizer: any Tokenizer, environment: ORTEnv, session: ORTSession)? {
        if let loaded { return loaded }
        guard !failedLoad, files.isComplete else { return nil }
        let folder = files.directory
        do {
            let tokenizer = try Self.waiting { try await AutoTokenizer.from(modelFolder: folder) }
            let environment = try ORTEnv(loggingLevel: .warning)
            let options = try ORTSessionOptions()
            try options.setIntraOpNumThreads(4)
            if provider == .coreML {
                // The default NeuralNetwork format fails at run time on this graph.
                try options.appendCoreMLExecutionProvider(withOptionsV2: [
                    "ModelFormat": "MLProgram", "MLComputeUnits": "ALL",
                ])
            }
            let session = try ORTSession(env: environment,
                                         modelPath: folder.appendingPathComponent(Self.modelFile).path,
                                         sessionOptions: options)
            loaded = (tokenizer, environment, session)
            removeOtherRevisions()
            return loaded
        } catch {
            failedLoad = true
            Trace.line("granite embedder failed to load — \(error.localizedDescription)")
            return nil
        }
    }

    /// Once this revision loads, other revisions of this model are deleted.
    private func removeOtherRevisions() {
        if files.isBundled {
            let removed = files.removeDownloadedCopies()
            guard !removed.names.isEmpty else { return }
            Trace.line("granite embedder loaded from the app bundle, removed downloaded copies "
                       + "\(removed.names.joined(separator: ",")) bytes=\(removed.bytes)")
            return
        }
        guard files.directory.standardizedFileURL == Self.spec.defaultDirectory.standardizedFileURL else { return }
        let removed = files.removeOtherRevisions()
        guard !removed.names.isEmpty else { return }
        Trace.line("granite embedder removed old model revisions \(removed.names.joined(separator: ","))"
                   + " bytes=\(removed.bytes)")
    }

    /// The tokenizer loader is async; the embedding seam is not.
    static func waiting<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do { box.set(.success(try await work())) } catch { box.set(.failure(error)) }
            done.signal()
        }
        done.wait()
        return try box.get()
    }

    private final class ResultBox<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<T, any Error>?
        func set(_ value: Result<T, any Error>) { lock.withLock { result = value } }
        func get() throws -> T {
            guard let result = lock.withLock({ result }) else { throw CancellationError() }
            return try result.get()
        }
    }
}

extension BoardRetrievalService {
    /// No fallback: until Granite is downloaded nothing is embedded. `isEnabled` is the RAG switch.
    public static func local(store: any BoardChunkStore, modelDirectory: URL? = nil,
                             lexicalCache: (any BoardLexicalCaching)? = nil,
                             isEnabled: @escaping @Sendable () -> Bool = { true },
                             waitsForEmbedder: Bool = false) -> BoardRetrievalService {
        BoardRetrievalService(
            store: store,
            indexEmbedder: GraniteEmbedder(directory: modelDirectory),
            queryEmbedder: GraniteEmbedder(directory: modelDirectory),
            lexicalCache: lexicalCache,
            isEnabled: isEnabled, waitsForEmbedder: waitsForEmbedder)
    }
}
