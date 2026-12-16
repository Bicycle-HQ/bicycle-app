import Base
import Foundation

/// The retrieval index's storage in memory, for a host without SQLite (the web's wasm core).
/// Keyword search is BM25 over title (weight 2) and text (weight 1), as `Journal`'s FTS5; porter
/// stemming is approximated.
public final class InMemoryBoardChunkStore: BoardChunkStore, @unchecked Sendable {
    private struct Row {
        var chunk: BoardChunk
        var contentHash: String
        var titleTerms: [String: Int]
        var textTerms: [String: Int]
        var length: Int
        var revision: String?
        var vector: [Float]?
    }

    private let lock = NSLock()
    private var rows: [Int64: Row] = [:]
    /// Chunk ids per board and source, in ordinal order.
    private var sources: [UUID: [String: [Int64]]] = [:]
    private var nextID: Int64 = 1
    private var indexed: Set<UUID> = []

    public init() {}

    @discardableResult
    public func upsertBoardSource(_ source: BoardRetrievalSource, chunks: [String]) throws -> Bool {
        let hash = source.contentHash
        lock.lock(); defer { lock.unlock() }
        if let first = sources[source.boardID]?[source.sourceID]?.first, rows[first]?.contentHash == hash {
            return false
        }
        deleteSource(boardID: source.boardID, sourceID: source.sourceID)
        let titleTerms = Self.counts(Self.terms(source.title))
        var ids: [Int64] = []
        for (ordinal, text) in chunks.enumerated() {
            let id = nextID
            nextID += 1
            let textTerms = Self.counts(Self.terms(text))
            rows[id] = Row(chunk: BoardChunk(id: id, boardID: source.boardID, sourceID: source.sourceID,
                                             ordinal: ordinal, kind: source.kind, provenance: source.provenance,
                                             title: source.title, locator: source.locator, text: text,
                                             recordedAt: source.recordedAt),
                           contentHash: hash, titleTerms: titleTerms, textTerms: textTerms,
                           length: textTerms.values.reduce(0, +) + titleTerms.values.reduce(0, +))
            ids.append(id)
        }
        sources[source.boardID, default: [:]][source.sourceID] = ids
        return true
    }

    public func removeBoardSources(boardID: UUID, sourceIDs: [String]) throws {
        lock.lock(); defer { lock.unlock() }
        for sourceID in sourceIDs { deleteSource(boardID: boardID, sourceID: sourceID) }
    }

    public func boardSourceIDs(boardID: UUID, kind: BoardSourceKind) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        return (sources[boardID] ?? [:]).compactMap { sourceID, ids in
            ids.first.flatMap { rows[$0] }?.chunk.kind == kind ? sourceID : nil
        }.sorted()
    }

    public func boardSourceContentHash(boardID: UUID, sourceID: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return sources[boardID]?[sourceID]?.first.flatMap { rows[$0] }?.contentHash
    }

    public func boardChunkIDs(boardID: UUID, sourceIDs: [String]) throws -> [Int64] {
        lock.lock(); defer { lock.unlock() }
        return sourceIDs.flatMap { sources[boardID]?[$0] ?? [] }
    }

    public func boardChunksNeedingEmbedding(preferring boardID: UUID?, revision: String, limit: Int,
                                            documentsFirst: Bool) throws -> [BoardChunk] {
        guard let boardID else { return [] }
        lock.lock(); defer { lock.unlock() }
        return Array(boardRows(boardID)
            .filter { $0.revision != revision && $0.chunk.kind != .code }
            .map(\.chunk)
            .sorted { $0.id < $1.id }
            .prefix(max(1, limit)))
    }

    public func storeBoardChunkEmbedding(chunkID: Int64, revision: String, vector: [Float]) throws {
        lock.lock(); defer { lock.unlock() }
        rows[chunkID]?.revision = revision
        rows[chunkID]?.vector = vector
    }

    public func isBoardIndexed(boardID: UUID) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        return indexed.contains(boardID)
    }

    public func markBoardIndexed(boardID: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        indexed.insert(boardID)
    }

    public func boardVectors(forEmbeddingKeys keys: [String], revision: String) throws -> [String: [Float]] {
        let wanted = Set(keys)
        lock.lock(); defer { lock.unlock() }
        var found: [String: [Float]] = [:]
        for row in rows.values where row.revision == revision {
            guard let vector = row.vector, !vector.isEmpty else { continue }
            let key = row.chunk.embeddingKey
            if wanted.contains(key) { found[key] = vector }
        }
        return found
    }

    public func lexicalBoardChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64] {
        let queryTerms = Array(Self.queryTerms(query))
        guard limit > 0, !queryTerms.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        let board = boardRows(boardID)
        guard !board.isEmpty else { return [] }
        // Okapi BM25 (k1 1.2, b 0.75), FTS5's constants.
        let count = Double(board.count)
        let average = max(1, Double(board.reduce(0) { $0 + $1.length }) / count)
        var scored: [(id: Int64, score: Double)] = []
        for row in board {
            var score = 0.0
            for term in queryTerms {
                let frequency = 2.0 * Double(row.titleTerms[term] ?? 0) + Double(row.textTerms[term] ?? 0)
                guard frequency > 0 else { continue }
                let holding = Double(board.lazy.filter { $0.titleTerms[term] != nil || $0.textTerms[term] != nil }.count)
                let idf = log((count - holding + 0.5) / (holding + 0.5) + 1)
                score += idf * frequency * 2.2 / (frequency + 1.2 * (0.25 + 0.75 * Double(row.length) / average))
            }
            if score > 0 { scored.append((row.chunk.id, score)) }
        }
        return scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }
            .prefix(limit).map(\.id)
    }

    public func boardChunkVectors(boardID: UUID, revision: String) throws -> BoardVectorMatrix {
        lock.lock(); defer { lock.unlock() }
        let held = boardRows(boardID).filter { $0.revision == revision && !($0.vector ?? []).isEmpty }
            .sorted { $0.chunk.id < $1.chunk.id }
        guard let dimension = held.first?.vector?.count else { return .empty }
        var ids: [Int64] = []
        var values: [Float] = []
        for row in held where row.vector?.count == dimension {
            ids.append(row.chunk.id)
            values += row.vector ?? []
        }
        return BoardVectorMatrix(ids: ids, dimension: dimension, values: values)
    }

    public func boardChunks(ids: [Int64]) throws -> [BoardChunk] {
        lock.lock(); defer { lock.unlock() }
        return ids.compactMap { rows[$0]?.chunk }
    }

    public func boardChunks(boardID: UUID, sourceID: String) throws -> [BoardChunk] {
        lock.lock(); defer { lock.unlock() }
        return (sources[boardID]?[sourceID] ?? []).compactMap { rows[$0]?.chunk }
    }

    public func boardSourceHeads(boardID: UUID) throws -> [BoardChunk] {
        lock.lock(); defer { lock.unlock() }
        return (sources[boardID] ?? [:]).sorted { $0.key < $1.key }.compactMap { $0.value.first.flatMap { rows[$0] }?.chunk }
    }

    /// The web keeps no older memory table.
    public func allBoardMemories(boardID: UUID) throws -> [BoardMemory] { [] }

    // MARK: - Private (called with the lock held)

    private func boardRows(_ boardID: UUID) -> [Row] {
        (sources[boardID] ?? [:]).values.flatMap { $0.compactMap { rows[$0] } }
    }

    private func deleteSource(boardID: UUID, sourceID: String) {
        for id in sources[boardID]?[sourceID] ?? [] { rows[id] = nil }
        sources[boardID]?[sourceID] = nil
    }

    // MARK: - Terms

    /// `Journal.memoryMatch`'s stop words.
    static let stopWords: Set<String> = ["a", "an", "and", "are", "as", "at", "be", "been", "but", "by", "can",
        "could", "did", "do", "does", "for", "from", "had", "has", "have", "he", "her", "his", "how", "i", "if",
        "in", "is", "it", "its", "me", "my", "not", "of", "on", "or", "our", "s", "say", "said", "she", "should",
        "so", "some", "t", "tell", "than", "that", "the", "their", "them", "there", "these", "they", "this",
        "those", "to", "us", "was", "we", "were", "what", "when", "where", "which", "who", "why", "will",
        "with", "would", "you", "your"]

    static func terms(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.map(stem)
    }

    /// At most sixteen distinct terms of the first 2,000 characters, stop words left out, as
    /// `Journal.memoryMatch` builds its query.
    static func queryTerms(_ query: String) -> [String] {
        var seen = Set<String>()
        let words = String(query.prefix(2_000)).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stopWords.contains($0) }
            .map(stem)
            .filter { seen.insert($0).inserted }
        return Array(words.prefix(16))
    }

    static func stem(_ word: String) -> String {
        for suffix in ["ing", "ed", "es", "s"] where word.count > suffix.count + 2 && word.hasSuffix(suffix) {
            if suffix == "s" && word.hasSuffix("ss") { return word }
            return String(word.dropLast(suffix.count))
        }
        return word
    }

    private static func counts(_ terms: [String]) -> [String: Int] {
        terms.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }
}

/// No embedding model: every search is keyword-only.
public struct NoBoardEmbedder: BoardTextEmbedding {
    public init() {}
    public var revision: String { "none" }
    public var isReady: Bool { false }
    public func prepare() -> Bool { false }
    public func vector(for text: String) throws -> [Float]? { nil }
}
