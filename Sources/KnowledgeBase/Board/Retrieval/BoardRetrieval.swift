import Base
import Crypto
import Foundation

// Board-scoped hybrid index: FTS5 plus sentence embeddings, fused by reciprocal rank. Storage lives in `JournalKit`.

/// Feeds a small ranking prior and the provenance line the voice model reads.
public enum BoardSourceKind: String, Sendable, Equatable, CaseIterable {
    case memory
    /// No longer indexed (it is in every prompt); kept so old rows can be named and removed.
    case workingMemory = "working-memory"
    case island
    case doc
    case record
    case overview
    case source
    case subsystem
    case flow
    /// Keyword index only: code chunks are never embedded.
    case code
}

/// `sourceID` is stable across rewrites, so a changed source replaces its chunks.
public struct BoardRetrievalSource: Sendable, Equatable {
    public let boardID: UUID
    public let sourceID: String
    public let kind: BoardSourceKind
    public let provenance: String
    public let title: String
    public let locator: String
    public let text: String
    public let recordedAt: Date

    public init(boardID: UUID, sourceID: String, kind: BoardSourceKind, provenance: String,
                title: String, locator: String = "", text: String, recordedAt: Date = Date()) {
        self.boardID = boardID
        self.sourceID = sourceID
        self.kind = kind
        self.provenance = provenance
        self.title = title
        self.locator = locator
        self.text = text
        self.recordedAt = recordedAt
    }

    /// The timestamp is left out: the same finding saved twice is the same content.
    public var contentHash: String {
        let joined = [kind.rawValue, provenance, title, locator, text].joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// One document per source URL or path: newer findings replace that source's earlier ones.
    public static func memories(_ memories: [BoardMemory], boardID: UUID,
                                recordedAt: Date = Date()) -> [BoardRetrievalSource] {
        let valid = memories.compactMap(\.validated)
        var order: [String] = []
        var grouped: [String: [BoardMemory]] = [:]
        for memory in valid {
            if grouped[memory.source] == nil { order.append(memory.source) }
            grouped[memory.source, default: []].append(memory)
        }
        return order.map { source in
            let records = grouped[source] ?? []
            let text = records.count == 1
                ? records[0].text
                : records.map { "\($0.title): \($0.text)" }.joined(separator: "\n\n")
            let locators = records.map(\.locator).filter { !$0.isEmpty }
            return BoardRetrievalSource(
                boardID: boardID, sourceID: "memory:\(source)", kind: .memory, provenance: source,
                title: records.first?.title ?? source,
                locator: locators.first ?? "",
                text: text,
                recordedAt: records.compactMap(\.recordedAt).max() ?? recordedAt)
        }
    }
}

public struct BoardChunk: Sendable, Equatable {
    public let id: Int64
    public let boardID: UUID
    public let sourceID: String
    public let ordinal: Int
    public let kind: BoardSourceKind
    public let provenance: String
    public let title: String
    public let locator: String
    public let text: String
    public let recordedAt: Date

    public init(id: Int64, boardID: UUID, sourceID: String, ordinal: Int, kind: BoardSourceKind,
                provenance: String, title: String, locator: String, text: String, recordedAt: Date) {
        self.id = id
        self.boardID = boardID
        self.sourceID = sourceID
        self.ordinal = ordinal
        self.kind = kind
        self.provenance = provenance
        self.title = title
        self.locator = locator
        self.text = text
        self.recordedAt = recordedAt
    }

    /// The title carries meaning the chunk body may only refer to.
    public var embeddingText: String { Self.embeddingText(title: title, text: text) }

    public static func embeddingText(title: String, text: String) -> String {
        title.isEmpty ? text : "\(title)\n\(text)"
    }

    /// Identical keys share a vector, so duplicates are never re-embedded (28,699 chunks held 10,404 distinct texts).
    public var embeddingKey: String { Self.embeddingKey(title: title, text: text) }

    public static func embeddingKey(title: String, text: String) -> String {
        SHA256.hash(data: Data(embeddingText(title: title, text: text).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// An empty vector marks a chunk the embedder could not read.
public struct BoardChunkEmbedding: Sendable, Equatable {
    public let chunkID: Int64
    public let embeddingKey: String
    public let vector: [Float]

    public init(chunkID: Int64, embeddingKey: String, vector: [Float]) {
        self.chunkID = chunkID
        self.embeddingKey = embeddingKey
        self.vector = vector
    }
}

/// Talk waits for half the project's document chunks; the rest embed in the background.
public struct BoardEmbeddingProgress: Sendable, Equatable {
    public var l2Total: Int
    public var l2Embedded: Int
    public var total: Int
    public var embedded: Int
    /// Counts files, not chunks. A file is done when every chunk is embedded.
    public var l2Files: Int
    public var l2FilesDone: Int
    public var docFiles: Int
    public var docFilesDone: Int
    /// Counted apart from `isL2`, so moving a kind in or out of L2 leaves them unchanged.
    public var documentChunks: Int
    public var documentChunksEmbedded: Int
    public var documentFiles: Int
    public var documentFilesDone: Int
    /// False when no embedding model is available: nothing is waited for.
    public var semanticAvailable: Bool
    /// False for a board first indexed when it opened: progress shows, but Talk does not wait.
    public var holdsTalk: Bool = true
    /// Talk waits for the in-memory keyword index regardless of `holdsTalk`.
    public var keywordIndexPending: Bool = false

    public init(l2Total: Int, l2Embedded: Int, total: Int, embedded: Int,
                l2Files: Int = 0, l2FilesDone: Int = 0, docFiles: Int = 0, docFilesDone: Int = 0,
                documentChunks: Int = 0, documentChunksEmbedded: Int = 0,
                documentFiles: Int = 0, documentFilesDone: Int = 0,
                semanticAvailable: Bool = true) {
        self.l2Total = l2Total
        self.l2Embedded = l2Embedded
        self.total = total
        self.embedded = embedded
        self.l2Files = l2Files
        self.l2FilesDone = l2FilesDone
        self.docFiles = docFiles
        self.docFilesDone = docFilesDone
        self.documentChunks = documentChunks
        self.documentChunksEmbedded = documentChunksEmbedded
        self.documentFiles = documentFiles
        self.documentFilesDone = documentFilesDone
        self.semanticAvailable = semanticAvailable
    }

    public var l2Pending: Bool { semanticAvailable && l2Embedded < l2Total }
    public var docsPending: Bool { semanticAvailable && embedded < total }

    /// Share of document chunks embedded before Talk opens.
    public static let talkDocumentShare = 0.5

    /// 1 when there are no documents or no embedding model.
    public var documentShare: Double {
        guard semanticAvailable, documentChunks > 0 else { return 1 }
        return Double(documentChunksEmbedded) / Double(documentChunks)
    }

    /// The first L1 is held separately (`SessionManager.contextState`).
    public var talkReady: Bool { !keywordIndexPending && documentShare >= Self.talkDocumentShare }

    public var line: String? {
        if documentShare < Self.talkDocumentShare {
            return "Loading knowledge base · \(Self.count(documentFilesDone)) of \(Self.count(documentFiles)) documents"
        }
        if keywordIndexPending { return "Loading knowledge base" }
        if docsPending {
            let done = l2FilesDone + docFilesDone
            let files = l2Files + docFiles
            return "Indexing project docs in the background · \(Self.count(done)) of \(Self.count(files)) files"
        }
        return nil
    }

    private static func count(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}

extension BoardChunk {
    /// L2 is the voice model's detailed memory; other documents and source files are fallback only.
    public var isL2: Bool {
        switch kind {
        // Module entries are L2 but never hold Talk. Source files are never embedded.
        case .workingMemory, .code: return false
        case .doc: return locator.hasPrefix(Self.l2DocumentPrefix)
        default: return true
        }
    }

    public static let l2DocumentPrefix = "docs/llm-wiki/"
}

public struct BoardPassage: Sendable, Equatable {
    public let chunk: BoardChunk
    public var score: Double
    /// 1-based; `nil` when that lane did not return it.
    public var lexicalRank: Int?
    public var semanticRank: Int?
    public var similarity: Float?
    public var relevance: Double?
    /// 0–1: local ColBERT MaxSim over query token count, or Jev's probability. Not read by any rule yet.
    public var rerankScore: Double?
    /// The reranker timed out or failed; the recall result tells the voice model the order is unranked.
    public var unranked = false
    /// May be shorter than `chunk.text` when the turn's character budget ran out.
    public var text: String

    public init(chunk: BoardChunk, score: Double, lexicalRank: Int? = nil, semanticRank: Int? = nil,
                similarity: Float? = nil, relevance: Double? = nil, rerankScore: Double? = nil,
                text: String? = nil) {
        self.chunk = chunk
        self.score = score
        self.lexicalRank = lexicalRank
        self.semanticRank = semanticRank
        self.similarity = similarity
        self.relevance = relevance
        self.rerankScore = rerankScore
        self.text = text ?? chunk.text
    }
}

public struct BoardVectorMatrix: Sendable, Equatable {
    public let ids: [Int64]
    public let dimension: Int
    /// `ids.count * dimension` normalized Float32 values.
    public let values: [Float]

    public init(ids: [Int64], dimension: Int, values: [Float]) {
        self.ids = ids
        self.dimension = dimension
        self.values = values
    }

    public static let empty = BoardVectorMatrix(ids: [], dimension: 0, values: [])
}

// MARK: - Seams

/// Lives here so `CanvasCore` never links SQLite.
public protocol BoardChunkStore: Sendable {
    /// Returns false, writing nothing, when the hash is unchanged or the board was deleted.
    @discardableResult
    func upsertBoardSource(_ source: BoardRetrievalSource, chunks: [String]) throws -> Bool
    func removeBoardSources(boardID: UUID, sourceIDs: [String]) throws
    func boardSourceIDs(boardID: UUID, kind: BoardSourceKind) throws -> [String]
    func boardSourceContentHash(boardID: UUID, sourceID: String) throws -> String?
    /// So the in-memory vectors can drop replaced or removed chunks.
    func boardChunkIDs(boardID: UUID, sourceIDs: [String]) throws -> [Int64]
    /// Only the open board is embedded; none when `boardID` is nil. Documents go ahead of L2 while
    /// `documentsFirst`, L2 ahead of the rest after.
    func boardChunksNeedingEmbedding(preferring boardID: UUID?, revision: String, limit: Int,
                                     documentsFirst: Bool) throws -> [BoardChunk]
    /// Excludes back-off chunks in the query itself, so they never take a place in the batch.
    func boardChunksNeedingEmbedding(preferring boardID: UUID?, revision: String, limit: Int,
                                     documentsFirst: Bool, excluding excluded: Set<Int64>) throws -> [BoardChunk]
    /// An empty vector marks an unreadable chunk so it is not retried forever.
    func storeBoardChunkEmbedding(chunkID: Int64, revision: String, vector: [Float]) throws
    /// A board that existed before the index was rebuilt is not indexed and gets no backfill.
    func isBoardIndexed(boardID: UUID) throws -> Bool
    func markBoardIndexed(boardID: UUID) throws
    func storeBoardChunkEmbeddings(_ rows: [BoardChunkEmbedding], revision: String) throws
    func boardVectors(forEmbeddingKeys keys: [String], revision: String) throws -> [String: [Float]]
    func boardEmbeddingProgress(boardID: UUID, revision: String) throws -> BoardEmbeddingProgress?
    func lexicalBoardChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64]
    func boardChunkVectors(boardID: UUID, revision: String) throws -> BoardVectorMatrix
    func boardChunks(ids: [Int64]) throws -> [BoardChunk]
    func boardChunks(boardID: UUID, sourceID: String) throws -> [BoardChunk]
    /// So the first build indexes findings saved before this index existed.
    func allBoardMemories(boardID: UUID) throws -> [BoardMemory]
    func boardSourceHeads(boardID: UUID) throws -> [BoardChunk]
}

extension BoardChunkStore {
    /// Over-fetches by the excluded count so the batch stays full.
    public func boardChunksNeedingEmbedding(preferring boardID: UUID?, revision: String, limit: Int,
                                            documentsFirst: Bool,
                                            excluding excluded: Set<Int64>) throws -> [BoardChunk] {
        guard !excluded.isEmpty else {
            return try boardChunksNeedingEmbedding(preferring: boardID, revision: revision, limit: limit,
                                                   documentsFirst: documentsFirst)
        }
        return Array(try boardChunksNeedingEmbedding(preferring: boardID, revision: revision,
                                                     limit: max(1, limit) + excluded.count,
                                                     documentsFirst: documentsFirst)
            .filter { !excluded.contains($0.id) }
            .prefix(max(1, limit)))
    }

    public func boardChunksNeedingEmbedding(preferring boardID: UUID?, revision: String,
                                            limit: Int) throws -> [BoardChunk] {
        try boardChunksNeedingEmbedding(preferring: boardID, revision: revision, limit: limit, documentsFirst: true)
    }

    public func boardSourceHeads(boardID: UUID) throws -> [BoardChunk] { [] }

    /// Removed chunks stay in memory; a query drops them when their chunks cannot be read.
    public func boardChunkIDs(boardID: UUID, sourceIDs: [String]) throws -> [Int64] { [] }

    public func storeBoardChunkEmbeddings(_ rows: [BoardChunkEmbedding], revision: String) throws {
        for row in rows { try storeBoardChunkEmbedding(chunkID: row.chunkID, revision: revision, vector: row.vector) }
    }

    public func boardVectors(forEmbeddingKeys keys: [String], revision: String) throws -> [String: [Float]] { [:] }

    public func boardChunks(boardID: UUID, sourceID: String) throws -> [BoardChunk] { [] }

    public func isBoardIndexed(boardID: UUID) throws -> Bool { true }
    public func markBoardIndexed(boardID: UUID) throws {}

    public func boardEmbeddingProgress(boardID: UUID, revision: String) throws -> BoardEmbeddingProgress? { nil }

    /// Always chunks; the upsert's own hash check keeps an unchanged source a no-op.
    public func boardSourceContentHash(boardID: UUID, sourceID: String) throws -> String? { nil }
}

public protocol BoardTextEmbedding: Sendable {
    /// A stored vector with a different revision is never compared with a fresh one; it is re-embedded.
    var revision: String { get }
    var isReady: Bool { get }
    /// May take hundreds of milliseconds; never call it on the voice path. False when no model is available.
    @discardableResult func prepare() -> Bool
    func vector(for text: String) throws -> [Float]?
    /// Adds the model's query prefix; stored chunks are embedded with `vector(for:)` and never carry it.
    func queryVector(for text: String) throws -> [Float]?
    /// The query's vector, or nil when not ready within `budget`. A remote embedder gives up at the
    /// budget so the turn goes on with keyword search.
    func queryVector(for text: String, within budget: Duration) async -> [Float]?
    /// One vector per text, in order.
    func vectors(for texts: [String]) throws -> [[Float]?]
    /// Discards the vector so the first real query does not pay the cold cost.
    func warmUp(phrase: String) throws -> BoardEmbeddingWarmUp
}

public struct BoardEmbeddingWarmUp: Sendable, Equatable {
    public var tokenize: Duration?
    public var model: Duration

    public init(tokenize: Duration?, model: Duration) {
        self.tokenize = tokenize
        self.model = model
    }

    public var total: Duration { (tokenize ?? .zero) + model }
}

extension BoardTextEmbedding {
    public func queryVector(for text: String) throws -> [Float]? { try vector(for: text) }

    public func queryVector(for text: String, within budget: Duration) async -> [Float]? {
        try? queryVector(for: text)
    }

    /// The whole query embed, timed as one step.
    public func warmUp(phrase: String) throws -> BoardEmbeddingWarmUp {
        let clock = ContinuousClock()
        let started = clock.now
        _ = try queryVector(for: phrase)
        return BoardEmbeddingWarmUp(tokenize: nil, model: clock.now - started)
    }

    public func vectors(for texts: [String]) throws -> [[Float]?] {
        try texts.map { try vector(for: $0) }
    }
}

public protocol BoardRetrieving: Sendable {
    /// At most five passages, L2 first.
    func retrieve(query: String) async throws -> [BoardPassage]
    /// L2 first, then fallback; at most eight passages, no character limit.
    func recall(query: String) async throws -> [BoardPassage]
    /// A requirement, not only an extension method, so implementations run through `any BoardRetrieving`.
    func files(for passages: [BoardPassage]) async -> [BoardFile]
    /// Nil for a gone file. A requirement so the existential reaches the implementation and edited files are resent.
    func reload(_ files: [BoardFile]) async -> [String: BoardFile?]
}

extension Array where Element == BoardPassage {
    public func markedUnranked() -> [BoardPassage] {
        map { passage in
            var marked = passage
            marked.unranked = true
            return marked
        }
    }

    public var anyUnranked: Bool { contains(where: \.unranked) }
}

extension BoardRetrieving {
    public func recall(query: String) async throws -> [BoardPassage] { try await retrieve(query: query) }

    public func files(for passages: [BoardPassage]) async -> [BoardFile] {
        var order: [String] = []
        var texts: [String: (BoardChunk, [String])] = [:]
        for passage in passages {
            if texts[passage.chunk.sourceID] == nil { order.append(passage.chunk.sourceID) }
            texts[passage.chunk.sourceID, default: (passage.chunk, [])].1.append(passage.text)
        }
        return order.compactMap { id in
            guard let (chunk, parts) = texts[id] else { return nil }
            return BoardFile(sourceID: id, path: chunk.locator.isEmpty ? chunk.provenance : chunk.locator,
                             title: chunk.title, kind: chunk.kind, date: chunk.recordedAt,
                             text: parts.joined(separator: "\n\n"), whole: true)
        }
    }

    public func reload(_ files: [BoardFile]) async -> [String: BoardFile?] { [:] }
}

/// Applied after fusion and deduplication, before the final cut to five passages.
public protocol BoardReranking: Sendable {
    func rerank(query: String, candidates: [BoardPassage]) async throws -> [BoardPassage]
    var rerankMode: BoardRerankMode? { get }
    var localModelState: LocalRerankModelState? { get }
    var candidatePool: Int? { get }
}

extension BoardReranking {
    public var rerankMode: BoardRerankMode? { nil }
    public var localModelState: LocalRerankModelState? { nil }
    public var candidatePool: Int? { nil }
}

/// The "Re-ranking" setting.
public enum BoardRerankMode: String, Sendable, CaseIterable {
    case local
    case jev
    case off
}

public enum LocalRerankModelState: String, Sendable {
    case ready
    case downloading
    case failed
}

public protocol LocalBoardReranking: BoardReranking {
    var modelState: LocalRerankModelState { get }
}

public struct IdentityBoardReranker: BoardReranking {
    public init() {}
    public var rerankMode: BoardRerankMode? { .off }
    public func rerank(query: String, candidates: [BoardPassage]) async throws -> [BoardPassage] {
        candidates
    }
}

// MARK: - Settings

/// Stored as rows in the `app` settings domain: they belong to none of the six model-element configs.
public struct BoardRetrievalSettings: Sendable, Equatable {
    public static let enabledKey = "boardRetrievalEnabled"
    /// Replaces the old on/off `boardRetrievalJevRerank` row.
    public static let rerankModeKey = "boardRetrievalRerankMode"
    public static let jevBudgetKey = "boardRetrievalJevBudgetMs"
    public static let jevFloorKey = "boardRetrievalJevFloor"
    public static let speculativeKey = "boardRetrievalSpeculative"
    public static let keywordSearchKey = "boardRetrievalKeywordSearch"
    public static let fieldNames = [enabledKey, rerankModeKey, jevBudgetKey, jevFloorKey,
                                    speculativeKey, keywordSearchKey]

    /// Off by default. Off: nothing is indexed or embedded, no files in play, no `recall`, no archivist or overview.
    public let enabled: Bool

    /// Off by default; read only when RAG is on. On: the board is searched while the person speaks.
    public let speculative: Bool

    /// Off leaves only the embedding lane, for retrieval experiments.
    public let keywordSearchEnabled: Bool

    /// System One answers a two-document rerank in 410–755 ms; 250 ms always timed out.
    public static let defaultJevBudgetMilliseconds = 1_000
    public static let allowedJevBudget = 50...2_000

    /// Local by default.
    public let rerankMode: BoardRerankMode
    /// Jev also runs under `local` while the local model is not ready.
    public var jevRerankEnabled: Bool { rerankMode == .jev }
    /// After this, the fused order is used unchanged. Applies to both rerankers.
    public let jevRerankBudgetMilliseconds: Int
    /// `nil` (default) drops nothing.
    public let jevRelevanceFloor: Double?

    public init(enabled: Bool = false,
                rerankMode: BoardRerankMode = .local,
                jevRerankBudgetMilliseconds: Int = defaultJevBudgetMilliseconds,
                jevRelevanceFloor: Double? = nil,
                speculative: Bool = false,
                keywordSearchEnabled: Bool = true) {
        self.enabled = enabled
        self.speculative = speculative
        self.keywordSearchEnabled = keywordSearchEnabled
        self.rerankMode = rerankMode
        self.jevRerankBudgetMilliseconds = Swift.min(
            Swift.max(jevRerankBudgetMilliseconds, Self.allowedJevBudget.lowerBound),
            Self.allowedJevBudget.upperBound)
        self.jevRelevanceFloor = jevRelevanceFloor.map { Swift.min(Swift.max($0, 0), 1) }
    }

    public init(rows: [String: String]) {
        func flag(_ key: String) -> Bool {
            rows[key].map { ["true", "1", "yes"].contains($0.lowercased()) } ?? false
        }
        let budget = rows[Self.jevBudgetKey].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let floor = rows[Self.jevFloorKey].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        let mode = rows[Self.rerankModeKey].flatMap {
            BoardRerankMode(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased())
        }
        self.init(enabled: flag(Self.enabledKey),
                  rerankMode: mode ?? .local,
                  jevRerankBudgetMilliseconds: budget ?? Self.defaultJevBudgetMilliseconds,
                  jevRelevanceFloor: floor,
                  speculative: flag(Self.speculativeKey),
                  keywordSearchEnabled: rows[Self.keywordSearchKey].map {
                      ["true", "1", "yes"].contains($0.lowercased())
                  } ?? true)
    }

    public var rows: [String: String] {
        [
            Self.enabledKey: enabled ? "true" : "false",
            Self.rerankModeKey: rerankMode.rawValue,
            Self.jevBudgetKey: String(jevRerankBudgetMilliseconds),
            Self.jevFloorKey: jevRelevanceFloor.map { String($0) } ?? "",
            Self.speculativeKey: speculative ? "true" : "false",
            Self.keywordSearchKey: keywordSearchEnabled ? "true" : "false",
        ]
    }

    public func with(enabled: Bool? = nil, rerankMode: BoardRerankMode? = nil,
                     jevRerankBudgetMilliseconds: Int? = nil, speculative: Bool? = nil,
                     keywordSearchEnabled: Bool? = nil) -> BoardRetrievalSettings {
        BoardRetrievalSettings(enabled: enabled ?? self.enabled,
                               rerankMode: rerankMode ?? self.rerankMode,
                               jevRerankBudgetMilliseconds: jevRerankBudgetMilliseconds
                                   ?? self.jevRerankBudgetMilliseconds,
                               jevRelevanceFloor: jevRelevanceFloor,
                               speculative: speculative ?? self.speculative,
                               keywordSearchEnabled: keywordSearchEnabled ?? self.keywordSearchEnabled)
    }

    /// Autoclosures so only the chosen reranker is constructed. `floor` overrides
    /// `jevRelevanceFloor` for Jev only.
    public func reranker(local: @autoclosure () -> (any LocalBoardReranking)? = nil,
                         jev: @autoclosure () -> any BoardReranking,
                         floor: (@Sendable () -> Double?)? = nil,
                         trace: @escaping @Sendable (String) -> Void = { _ in }) -> any BoardReranking {
        let inner: any BoardReranking
        switch rerankMode {
        case .off:
            return IdentityBoardReranker()
        case .jev:
            inner = jev()
        case .local:
            guard let local = local() else { return IdentityBoardReranker() }
            inner = LocalFirstBoardReranker(local: local, fallback: jev())
        }
        let setting = jevRelevanceFloor
        return BudgetedBoardReranker(
            inner, budget: .milliseconds(jevRerankBudgetMilliseconds),
            floor: floor ?? { setting }, trace: trace)
    }
}
