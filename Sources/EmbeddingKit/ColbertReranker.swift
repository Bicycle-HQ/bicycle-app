import Accelerate
import Base
import KnowledgeBase
import Foundation
import Hub
import OnnxRuntimeBindings
import Tokenizers

/// mxbai-edge-colbert-v0-32m INT8 is the board's local reranker; MaxSim as next-plaid-onnx runs it.
public final class ColbertReranker: LocalBoardReranking, @unchecked Sendable {
    public static let spec = LocalModelSpec(
        id: "mxbai-edge-colbert-v0-32m-onnx",
        displayName: "mxbai-edge-colbert",
        repository: "lightonai/mxbai-edge-colbert-v0-32m-onnx",
        revision: "149441b7fd4f7a85cd73f050a4216f9fb96132a3",
        files: ["model_int8.onnx", "tokenizer.json", "onnx_config.json"],
        approximateBytes: 36_800_000)

    public static let shared = ColbertReranker()

    static let dimension = 64
    static let queryLength = 48
    static let documentLength = 512
    static let queryMarker = 50_368
    static let documentMarker = 50_369
    static let padToken = 50_284
    static let skiplistWords = ["!", "\"", "#", "$", "%", "&", "'", "(", ")", "*", "+", ",", "-", ".", "/",
                                ":", ";", "<", "=", ">", "?", "@", "[", "\\", "]", "^", "_", "`", "{", "|",
                                "}", "~"]
    /// Shortest first so short passages are not padded to the longest.
    static let runBatch = 4
    /// Reorder the top 20 fused candidates.
    public static let pool = 20
    static let cacheLimit = 4_000

    public let files: LocalModelFiles

    private struct Model {
        let tokenizer: any Tokenizer
        let environment: ORTEnv
        let session: ORTSession
        let skiplist: Set<Int>
    }

    struct PassageVectors {
        let count: Int
        let transposed: [Float]
    }

    private let lock = NSLock()
    private var loaded: Model?
    private var failedLoad = false
    private var cache: [String: PassageVectors] = [:]

    public init(directory: URL? = nil) {
        files = LocalModelFiles(spec: Self.spec, directory: directory)
    }

    public var rerankMode: BoardRerankMode? { .local }
    public var localModelState: LocalRerankModelState? { modelState }
    public var candidatePool: Int? { Self.pool }

    public var modelState: LocalRerankModelState {
        lock.lock(); defer { lock.unlock() }
        if loaded != nil { return .ready }
        if failedLoad || LocalModelDownloadFailures.contains(Self.spec.id) { return .failed }
        return files.isComplete ? .ready : .downloading
    }

    /// The app calls it when a conversation opens so the first rerank does not pay for it.
    @discardableResult
    public func prepare() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return loadLocked() != nil
    }

    public func rerank(query: String, candidates: [BoardPassage]) async throws -> [BoardPassage] {
        guard !candidates.isEmpty else { return candidates }
        let scores = try score(query: query, passages: candidates.map { (Self.cacheKey($0), $0.text) })
        guard let scores else { return candidates }
        var scored = Array(zip(candidates.indices, candidates)).map { index, passage -> (Int, BoardPassage) in
            var passage = passage
            passage.rerankScore = scores[index]
            return (index, passage)
        }
        scored.sort { ($0.1.rerankScore ?? 0) != ($1.1.rerankScore ?? 0)
            ? ($0.1.rerankScore ?? 0) > ($1.1.rerankScore ?? 0) : $0.0 < $1.0 }
        return scored.map(\.1)
    }

    /// `nil` when the model is not loaded; a `nil` key skips the cache.
    public func score(query: String, passages: [(key: String?, text: String)]) throws -> [Double]? {
        lock.lock(); defer { lock.unlock() }
        guard let model = loadLocked() else { return nil }
        guard let queryIDs = Self.prepared(Self.tokens(model.tokenizer, query), marker: Self.queryMarker,
                                           maxLength: Self.queryLength)
        else { return passages.map { _ in 0 } }
        // [CLS], [Q] and [SEP] match every passage about equally and squeeze the scores together.
        let queryRow = try Self.run(model.session, [queryIDs])[0]
        let queryCount = queryIDs.count - 3
        guard queryCount > 0 else { return passages.map { _ in 0 } }
        let queryVectors = Array(queryRow[(2 * Self.dimension)..<((queryIDs.count - 1) * Self.dimension)])

        let passages = passages + Self.references.enumerated().map {
            (key: Optional("reference:\($0.offset)"), text: $0.element)
        }
        var documents = [PassageVectors?](repeating: nil, count: passages.count)
        var missing: [(index: Int, ids: [Int])] = []
        for (index, passage) in passages.enumerated() {
            if let key = passage.key, let hit = cache[key] {
                documents[index] = hit
                continue
            }
            if let ids = Self.prepared(Self.tokens(model.tokenizer, passage.text), marker: Self.documentMarker,
                                       maxLength: Self.documentLength) {
                missing.append((index, ids))
            }
        }
        missing.sort { $0.ids.count < $1.ids.count }
        for start in stride(from: 0, to: missing.count, by: Self.runBatch) {
            let group = Array(missing[start..<min(start + Self.runBatch, missing.count)])
            let rows = try Self.run(model.session, group.map(\.ids))
            for ((index, ids), row) in zip(group, rows) {
                let vectors = Self.passageVectors(row, ids: ids, skiplist: model.skiplist)
                documents[index] = vectors
                if let key = passages[index].key {
                    if cache.count >= Self.cacheLimit { cache.removeAll(keepingCapacity: true) }
                    cache[key] = vectors
                }
            }
        }
        let means = documents.map { document -> Double in
            guard let document, document.count > 0 else { return 0 }
            return Double(Self.maxSim(query: queryVectors, queryCount: queryCount, passage: document))
                / Double(queryCount)
        }
        let candidates = means.count - Self.references.count
        let baseline = means[candidates...].reduce(0, +) / Double(Self.references.count)
        return means[..<candidates].map { Self.normalizedScore($0, baseline: baseline) }
    }

    static func cacheKey(_ passage: BoardPassage) -> String {
        "\(passage.chunk.id):\(passage.text.hashValue)"
    }

    static func tokens(_ tokenizer: any Tokenizer, _ text: String) -> [Int] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return [] }
        return tokenizer.encode(text: trimmed)
    }

    static func prepared(_ ids: [Int], marker: Int, maxLength: Int) -> [Int]? {
        guard ids.count >= 2 else { return nil }
        if ids.count > maxLength - 1 {
            return [ids[0], marker] + ids[1..<(maxLength - 2)] + [ids[ids.count - 1]]
        }
        return [ids[0], marker] + ids[1...]
    }

    /// Noise floor: unrelated passages score 0.87–0.94 and the right one 0.93–0.97.
    static let references = [
        "The ferry crosses the bay every hour in summer and twice a day in winter, weather permitting.",
        "Knead the dough for ten minutes, cover it with a cloth and leave it to rise until doubled in size.",
        "The museum's east wing reopened after a two-year restoration of its painted ceilings.",
        "Swallows return to the barn each April and raise two broods before leaving in September.",
        "The cyclist held a small lead over the final climb and crossed the line alone.",
    ]

    /// (mean − floor) / (1 − floor), clamped to 0–1.
    static func normalizedScore(_ meanMaxSim: Double, baseline: Double) -> Double {
        let span = Swift.max(1 - baseline, 1e-6)
        return Swift.min(Swift.max((meanMaxSim - baseline) / span, 0), 1)
    }

    static func passageVectors(_ row: [Float], ids: [Int], skiplist: Set<Int>) -> PassageVectors {
        // [CLS], [D] and [SEP] are left out with the punctuation.
        let kept = ids.indices.dropFirst(2).dropLast().filter { !skiplist.contains(ids[$0]) }
        var transposed = [Float](repeating: 0, count: kept.count * dimension)
        for (column, token) in kept.enumerated() {
            for d in 0..<dimension { transposed[d * kept.count + column] = row[token * dimension + d] }
        }
        return PassageVectors(count: kept.count, transposed: transposed)
    }

    static func maxSim(query: [Float], queryCount: Int, passage: PassageVectors) -> Float {
        var similarities = [Float](repeating: 0, count: queryCount * passage.count)
        vDSP_mmul(query, 1, passage.transposed, 1, &similarities, 1,
                  vDSP_Length(queryCount), vDSP_Length(passage.count), vDSP_Length(dimension))
        var total: Float = 0
        similarities.withUnsafeBufferPointer { buffer in
            for row in 0..<queryCount {
                var best: Float = 0
                vDSP_maxv(buffer.baseAddress! + row * passage.count, 1, &best, vDSP_Length(passage.count))
                total += best
            }
        }
        return total
    }

    private static func run(_ session: ORTSession, _ rows: [[Int]]) throws -> [[Float]] {
        let length = rows.map(\.count).max() ?? 0
        var ids: [Int64] = []
        var mask: [Int64] = []
        ids.reserveCapacity(rows.count * length)
        mask.reserveCapacity(rows.count * length)
        for row in rows {
            ids += row.map(Int64.init) + [Int64](repeating: Int64(padToken), count: length - row.count)
            mask += [Int64](repeating: 1, count: row.count) + [Int64](repeating: 0, count: length - row.count)
        }
        let shape = [NSNumber(value: rows.count), NSNumber(value: length)]
        let outputs = try session.run(withInputs: ["input_ids": try tensor(ids, shape: shape),
                                                   "attention_mask": try tensor(mask, shape: shape)],
                                      outputNames: ["output"], runOptions: nil)
        guard let output = outputs["output"] else { return rows.map { _ in [] } }
        let data = try output.tensorData() as Data
        return data.withUnsafeBytes { raw -> [[Float]] in
            let floats = raw.bindMemory(to: Float.self)
            return rows.enumerated().map { index, row in
                var out = [Float](repeating: 0, count: row.count * dimension)
                for token in 0..<row.count {
                    let start = (index * length + token) * dimension
                    let raw = Array(floats[start..<(start + dimension)])
                    let vector = BoardVectorMath.normalized(raw) ?? raw
                    out.replaceSubrange((token * dimension)..<((token + 1) * dimension), with: vector)
                }
                return out
            }
        }
    }

    private static func tensor(_ values: [Int64], shape: [NSNumber]) throws -> ORTValue {
        let data = values.withUnsafeBufferPointer { NSMutableData(bytes: $0.baseAddress!, length: $0.count * 8) }
        return try ORTValue(tensorData: data, elementType: .int64, shape: shape)
    }

    private func loadLocked() -> Model? {
        if let loaded { return loaded }
        guard !failedLoad, files.isComplete else { return nil }
        let folder = files.directory
        do {
            // The export has no `tokenizer_config.json`; this class selects the generic fast tokenizer.
            let data = try Data(contentsOf: folder.appendingPathComponent("tokenizer.json"))
            guard let json = try JSONSerialization.jsonObject(with: data) as? [NSString: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let tokenizer = try AutoTokenizer.from(
                tokenizerConfig: Config(["tokenizer_class": "PreTrainedTokenizerFast"] as [NSString: Any]),
                tokenizerData: Config(json))
            let skiplist = Set(Self.skiplistWords.compactMap { tokenizer.convertTokenToId($0) })
            let environment = try ORTEnv(loggingLevel: .warning)
            let options = try ORTSessionOptions()
            try options.setIntraOpNumThreads(4)
            let session = try ORTSession(env: environment,
                                         modelPath: folder.appendingPathComponent("model_int8.onnx").path,
                                         sessionOptions: options)
            loaded = Model(tokenizer: tokenizer, environment: environment, session: session, skiplist: skiplist)
            // Loaded from the app bundle: the downloaded copies are deleted.
            let removed = files.removeDownloadedCopies()
            if !removed.names.isEmpty {
                Trace.line("colbert reranker loaded from the app bundle, removed downloaded copies "
                           + "\(removed.names.joined(separator: ",")) bytes=\(removed.bytes)")
            }
            return loaded
        } catch {
            failedLoad = true
            Trace.line("colbert reranker failed to load — \(error.localizedDescription)")
            return nil
        }
    }
}
