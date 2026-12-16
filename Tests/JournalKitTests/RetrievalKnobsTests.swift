import Foundation
import Testing
import KnowledgeBase
@testable import JournalKit

/// Stored retrieval knobs apply only in dev mode; otherwise the shipped values apply, read per query.
struct RetrievalKnobsTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-0000000CA7A2")!
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("the effective knobs are the shipped ones with dev mode off and the stored ones with it on")
    func effectiveFollowsDevMode() {
        var stored = BoardRetrievalKnobs.shipped
        stored.lexicalLimit = 7
        stored.semanticLimit = 9
        stored.minimumSimilarity = 0.4
        stored.rrfK = 30
        stored.rerankPool = 6
        stored.maxPassages = 3
        stored.recallPassages = 4

        #expect(BoardRetrievalKnobs.effective(devModeOn: false, stored: stored) == .shipped)
        #expect(BoardRetrievalKnobs.effective(devModeOn: true, stored: stored) == stored)

        // The shipped values are today's defaults, read from where they live.
        let defaults = BoardRetrievalOptions()
        #expect(BoardRetrievalKnobs.shipped.lexicalLimit == defaults.lexicalLimit)
        #expect(BoardRetrievalKnobs.shipped.semanticLimit == defaults.semanticLimit)
        #expect(BoardRetrievalKnobs.shipped.minimumSimilarity == Double(defaults.minimumSimilarity))
        #expect(BoardRetrievalKnobs.shipped.rrfK == defaults.fusion.rrfK)
        #expect(BoardRetrievalKnobs.shipped.rerankPool == defaults.rerankPool)
        #expect(BoardRetrievalKnobs.shipped.maxPassages == defaults.maxPassages)
        #expect(BoardRetrievalKnobs.shipped.recallPassages == BoardRetriever.recallPassages)
    }

    @Test("a retriever whose provider returns two passages returns at most two")
    func providerCapsPassages() async throws {
        let journal = try Journal.inMemory()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        // Only the open board is embedded.
        index.warm(boardID: Self.board)
        (1...6).forEach { n in
            index.upsert(BoardRetrievalSource(
                boardID: Self.board, sourceID: "record:j\(n)", kind: .record, provenance: "/p",
                title: "Record \(n)", text: "Echo canceller record \(n). The echo canceller adapts.",
                recordedAt: Self.at))
        }
        await index.drain()
        var knobs = BoardRetrievalKnobs.shipped
        knobs.maxPassages = 2
        let tuned = knobs
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: index.cache,
                                       knobs: { tuned }, trace: { _ in })

        let unlimited = try await BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: index.cache,
                                                 trace: { _ in })
            .retrieve(boardID: Self.board, query: "echo canceller")
        #expect(unlimited.count > 2)
        let passages = try await retriever.retrieve(boardID: Self.board, query: "echo canceller")
        #expect(passages.count == 2)
    }
}
