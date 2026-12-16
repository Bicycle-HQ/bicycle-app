import Foundation

/// RRF uses only ranks, so BM25 and cosine never share a scale. Priors are far smaller than a top rank step (~0.00026), so they only break ties.
public struct BoardRankFusion: Sendable, Equatable {
    public var rrfK: Double = 60
    public var lexicalWeight: Double = 1.0
    public var semanticWeight: Double = 1.0
    /// No time prior: each file goes to the voice model with its date, and the model decides what is newer.
    public var kindPrior: [BoardSourceKind: Double] = [
        .record: 0.0025, .overview: 0.0022, .subsystem: 0.0021, .flow: 0.0021,
        .memory: 0.002, .source: 0.0018,
        .doc: 0.0015, .code: 0.0012, .island: 0.001, .workingMemory: 0,
    ]

    public init() {}

    /// An id with no chunk (deleted between the lane read and this call) is dropped.
    public func fuse(lexical: [Int64], semantic: [(id: Int64, similarity: Float)],
                     chunks: [Int64: BoardChunk]) -> [BoardPassage] {
        var passages: [Int64: BoardPassage] = [:]
        for (index, id) in lexical.enumerated() {
            guard let chunk = chunks[id], passages[id]?.lexicalRank == nil else { continue }
            var passage = passages[id] ?? BoardPassage(chunk: chunk, score: prior(chunk))
            passage.lexicalRank = index + 1
            passage.score += lexicalWeight / (rrfK + Double(index + 1))
            passages[id] = passage
        }
        for (index, hit) in semantic.enumerated() {
            guard let chunk = chunks[hit.id], passages[hit.id]?.semanticRank == nil else { continue }
            var passage = passages[hit.id] ?? BoardPassage(chunk: chunk, score: prior(chunk))
            passage.semanticRank = index + 1
            passage.similarity = hit.similarity
            passage.score += semanticWeight / (rrfK + Double(index + 1))
            passages[hit.id] = passage
        }
        let ordered = passages.values.sorted {
            $0.score != $1.score ? $0.score > $1.score : $0.chunk.id < $1.chunk.id
        }
        var seenSources = Set<String>()
        return ordered.filter { seenSources.insert($0.chunk.sourceID).inserted }
    }

    private func prior(_ chunk: BoardChunk) -> Double {
        kindPrior[chunk.kind] ?? 0
    }

    /// The last that does not fit is cut at a word boundary when at least `minimumTail` characters remain.
    public static func select(_ candidates: [BoardPassage], maxPassages: Int, maxCharacters: Int,
                              minimumTail: Int = 200) -> [BoardPassage] {
        var chosen: [BoardPassage] = []
        var used = 0
        for candidate in candidates where chosen.count < maxPassages {
            let remaining = maxCharacters - used
            if candidate.text.count <= remaining {
                chosen.append(candidate)
                used += candidate.text.count
                continue
            }
            if remaining >= minimumTail {
                var cut = candidate
                var text = String(candidate.text.prefix(remaining - 1))
                if let space = text.lastIndex(where: \.isWhitespace) { text = String(text[..<space]) }
                cut.text = text + "…"
                chosen.append(cut)
            }
            break
        }
        return chosen
    }
}
