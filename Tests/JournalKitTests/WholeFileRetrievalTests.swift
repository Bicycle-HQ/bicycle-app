import Foundation
import Testing
import KnowledgeBase
@testable import JournalKit

// `files(for:)` and `reload(_:)` are `BoardRetrieving` requirements, so the retriever's own implementations run through `any BoardRetrieving`.
struct WholeFileRetrievalTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-0000000F11E5")!

    static func document() -> String {
        var paragraphs = ["# Ring buffer\n\nThe ring buffer holds four seconds of captured audio."]
        let topics = ["the mixer", "the resampler", "the gain stage", "the limiter", "the meter",
                      "the scheduler", "the clock", "the logger", "the settings file", "the tray icon"]
        for (index, topic) in topics.enumerated() {
            paragraphs.append("## Part \(index)\n\n" + String(repeating: "This section describes \(topic) in detail. ",
                                                                count: 12))
        }
        paragraphs.append("## Tail\n\nThe last line of the file names the owner: the audio team.")
        return paragraphs.joined(separator: "\n\n")
    }

    @Test("through any BoardRetrieving, a file under 8k tokens comes back whole and an edited one is reread")
    func wholeFileAndReload() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("voi204-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ring.md")
        let text = Self.document()
        try text.write(to: url, atomically: true, encoding: .utf8)
        #expect((text.count + 3) / 4 <= BoardFilesInPlay.wholeFileTokens)

        let journal = try Journal.inMemory()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        // Only the open board is embedded.
        index.warm(boardID: Self.board)
        index.upsert(BoardRetrievalSource(boardID: Self.board, sourceID: "doc:docs/ring.md", kind: .doc,
                                          provenance: url.path, title: "Ring buffer", locator: "docs/ring.md",
                                          text: text, recordedAt: Date(timeIntervalSince1970: 1_800_000_000)))
        await index.drain()
        let retriever: any BoardRetrieving = BoardRetriever(store: journal, embedder: ConceptEmbedder(),
                                                            cache: index.cache, trace: { _ in })
            .scoped(to: Self.board)

        let passages = try await retriever.retrieve(query: "ring buffer")
        #expect(!passages.isEmpty)
        let files = await retriever.files(for: passages)
        let file = try #require(files.first)
        #expect(files.count == 1)
        #expect(file.whole)
        #expect(file.text == text, "the whole file, not the \(passages.count) retrieved chunk(s) joined")
        #expect(file.path == "docs/ring.md")

        let edited = text + "\n\nAdded after the first turn: the buffer is now eight seconds."
        try edited.write(to: url, atomically: true, encoding: .utf8)
        let reloaded = await retriever.reload(files)
        let entry = try #require(reloaded["doc:docs/ring.md"], "the fallback reports no change at all")
        let fresh = try #require(entry, "the file is still there")
        #expect(fresh.text == edited, "the file in play is read again as edited")
    }
}
