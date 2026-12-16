import Foundation
import Testing
import KnowledgeBase
import GRDB
@testable import JournalKit

// `recall` returns L2 before the fallback.
struct RecallOrderTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-0000000CA7A1")!
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func source(_ id: String, _ text: String, kind: BoardSourceKind, title: String,
                       provenance: String = "/p", locator: String = "") -> BoardRetrievalSource {
        BoardRetrievalSource(boardID: board, sourceID: id, kind: kind, provenance: provenance, title: title,
                             locator: locator, text: text, recordedAt: at)
    }

    static func indexed(_ sources: [BoardRetrievalSource]) async throws -> (Journal, BoardRetrievalIndex) {
        let journal = try Journal.inMemory()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        // Only the open board is embedded.
        if let board = sources.first?.boardID { index.warm(boardID: board) }
        sources.forEach(index.upsert)
        await index.drain()
        return (journal, index)
    }

    // MARK: - recall

    @Test("recall returns L2 before the fallback, up to eight passages, uncut")
    func recallOrder() async throws {
        let long = String(repeating: "The echo canceller adapts its filter. ", count: 20)
        var sources = (1...6).map { Self.source("record:j\($0)", "Echo canceller record \($0). " + long,
                                                kind: .record, title: "Record \($0)") }
        sources += (1...4).map { Self.source("doc:docs/d\($0).md", "Echo canceller echo canceller doc \($0). " + long,
                                             kind: .doc, title: "Doc \($0)", locator: "docs/d\($0).md") }
        let (journal, index) = try await Self.indexed(sources)
        let retriever = BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: index.cache, trace: { _ in })
            .scoped(to: Self.board)

        let recalled = try await retriever.recall(query: "echo canceller")
        #expect(recalled.count == 8)
        #expect(recalled.prefix(6).allSatisfy { $0.chunk.isL2 })
        #expect(recalled.suffix(2).allSatisfy { !$0.chunk.isL2 })
        #expect(recalled.allSatisfy { !$0.text.hasSuffix("…") })

        let prefetched = try await retriever.retrieve(query: "echo canceller")
        #expect(prefetched.count == 5)
        #expect(prefetched.allSatisfy { $0.chunk.isL2 })
    }
}
