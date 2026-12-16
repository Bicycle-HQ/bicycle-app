import Foundation
import Testing
@testable import KnowledgeBase
@testable import JournalKit
@testable import EmbeddingKit

// Measurement, not a correctness test; off unless CANVAS_RETRIEVAL_BENCH=1. Embeds repo docs with Granite, then times warm retrieval end to end.
//   CANVAS_RETRIEVAL_BENCH=1 swift test --filter BoardRetrievalBenchmark
struct BoardRetrievalBenchmark {
    static let enabled = ProcessInfo.processInfo.environment["CANVAS_RETRIEVAL_BENCH"] == "1"

    static let questions = [
        "why does the echo canceller drop words",
        "how does the working memory get saved",
        "what does the turn router decide",
        "where does the authoring model get its prompt",
        "why is the prefix cache important for latency",
        "what happens when a background agent finishes",
        "how do islands get drawn on the board",
        "which text to speech engine do we use",
        "what did we decide about push to talk",
        "how are builders supposed to run tests",
        "what is the fast mode precedence",
        "how does the dispatch sheet choose a model",
        "what is Jev used for",
        "how long does the speech recognizer take to warm up",
        "where are settings stored",
        "what does the memory manager do after a job",
        "how are comprehension checks gated",
        "why did we choose a native app instead of a plugin",
        "what is the explanation ladder",
        "how does barge in work",
    ]
    static let smallTalk = ["thanks", "okay sounds good", "hmm let me think", "yes go ahead"]

    static func docsDirectory() -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            dir = dir.deletingLastPathComponent()
        }
        return dir.appendingPathComponent("docs")
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count - 1)).rounded())
        return sorted[max(0, min(sorted.count - 1, rank))]
    }

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    @Test("warm retrieval latency with Granite", .enabled(if: enabled))
    func warmRetrievalLatency() async throws {
        let board = UUID()
        let path = NSTemporaryDirectory() + "retrieval-bench-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let journal = try Journal(path: path)
        let service = BoardRetrievalService.local(store: journal)

        // A few hundred chunks from the repository's Markdown docs.
        let files = (FileManager.default.enumerator(at: Self.docsDirectory(), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "md" } ?? [])
            .sorted { $0.path < $1.path }
        var chunkTarget = 0
        for file in files where chunkTarget < 320 {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let pieces = BoardChunker.standard.chunks(text)
            chunkTarget += pieces.count
            service.index.upsert(BoardRetrievalSource(
                boardID: board, sourceID: "doc:\(file.lastPathComponent)", kind: .memory,
                provenance: file.path, title: file.deletingPathExtension().lastPathComponent, text: text))
        }
        let clock = ContinuousClock()
        let buildStart = clock.now
        service.warm(boardID: board)
        await service.index.drain()
        let buildTime = clock.now - buildStart
        let matrix = try journal.boardChunkVectors(boardID: board, revision: service.queryEmbedder.revision)
        print("bench: \(matrix.ids.count) chunks embedded, dimension \(matrix.dimension), "
              + "revision \(service.queryEmbedder.revision), build \(Self.milliseconds(buildTime) / 1_000) s")
        #expect(matrix.ids.count >= 200)

        service.queryEmbedder.prepare()
        let retriever = service.retriever(boardID: board, trace: { _ in })
        let base = VoiceContext.Assembled(prompt: String(repeating: "stable ", count: 1_000) + "\n# IN FLIGHT\n",
                                          cacheablePrefixLength: 7_000, hasFacts: true)
        // Warm-up: first query loads the vector matrix into the cache.
        _ = try await retriever.retrieve(query: "warm up")

        var totals: [Double] = []
        var injected: [Int] = []
        for round in 0..<5 {
            for question in Self.questions {
                let query = round == 0 ? question : "\(question) \(round)"
                let started = clock.now
                let outcome = await Deadline.race(.milliseconds(500)) { try await retriever.retrieve(query: query) }
                guard case let .value(passages) = outcome else { Issue.record("retrieval failed"); continue }
                let context = base.addingBoardEvidence(passages)
                totals.append(Self.milliseconds(clock.now - started))
                injected.append(context.prompt.count - base.prompt.count)
            }
        }
        print(String(format: "bench: warm retrieval end to end, %d queries: p50 %.1f ms, p95 %.1f ms, max %.1f ms",
                     totals.count, Self.percentile(totals, 0.5), Self.percentile(totals, 0.95), totals.max() ?? 0))
        print("bench: injected chars p50 \(Int(Self.percentile(injected.map(Double.init), 0.5))), "
              + "max \(injected.max() ?? 0)")

        // Top semantic similarity for small-talk questions, to judge the 0.3 floor.
        for query in Self.questions.prefix(5) + Self.smallTalk {
            guard let q = try service.queryEmbedder.vector(for: query) else { continue }
            let top = BoardVectorMath.nearest(q, in: matrix, k: 1).first?.similarity ?? 0
            let passages = try await retriever.retrieve(query: query)
            print(String(format: "bench: top cosine %.3f, %d passage(s) — %@", top, passages.count, query))
        }
        #expect(Self.percentile(totals, 0.95) <= 30, "the brief's budget: 30 ms p95 added before the request")
    }
}
