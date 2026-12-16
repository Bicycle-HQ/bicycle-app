import Foundation
import GRDB
import Testing
@testable import KnowledgeBase
@testable import JournalKit

// Measurement on a COPY of a real journal, not a correctness test: indexing speed, query latency p50/p95/max, and the spoken set's top-5 hit rate per embedder.
//
//   cp ~/.canvas-mac/journal.sqlite "$TMPDIR/bench.sqlite"
//   CANVAS_RETRIEVAL_BENCH_JOURNAL="$TMPDIR/bench.sqlite" \
//   CANVAS_RETRIEVAL_BENCH_BOARD=4DF492BB-DC33-46BD-AB10-4F6A4E579596 \
//   CANVAS_RETRIEVAL_BENCH_EMBEDDERS=granite,granite-coreml \
//   swift test --filter BoardBenchmark
//
// It refuses the live journal at ~/.canvas-mac/journal.sqlite.

struct BoardBenchmarkConfig: Equatable {
    let journalPath: String
    let boardID: UUID
    let embedders: [String]
    /// Where the Granite model files are, when it is one of the embedders.
    let modelDirectory: String?

    init?(environment: [String: String]) {
        guard let path = environment["CANVAS_RETRIEVAL_BENCH_JOURNAL"], !path.isEmpty,
              let board = environment["CANVAS_RETRIEVAL_BENCH_BOARD"].flatMap(UUID.init(uuidString:))
        else { return nil }
        let live = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".canvas-mac/journal.sqlite").standardizedFileURL.resolvingSymlinksInPath().path
        guard URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path != live else { return nil }
        journalPath = path
        boardID = board
        embedders = (environment["CANVAS_RETRIEVAL_BENCH_EMBEDDERS"] ?? "granite")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        modelDirectory = environment["CANVAS_RETRIEVAL_BENCH_MODEL_DIR"]
    }

    static let current = BoardBenchmarkConfig(environment: ProcessInfo.processInfo.environment)
}

/// One spoken question and the sources that answer it, matched on title or locator, ignoring case.
struct BenchQuestion: Sendable {
    let spoken: String
    let expected: [String]

    func hit(_ chunk: BoardChunk) -> Bool {
        let haystack = (chunk.title + "\n" + chunk.locator + "\n" + chunk.sourceID).lowercased()
        return expected.contains { haystack.contains($0.lowercased()) }
    }
}

struct BoardBenchmarkResult: CustomStringConvertible {
    var embedder = ""
    var revision = ""
    var dimension = 0
    var chunks = 0
    var embedded = 0
    var indexingSeconds = 0.0
    var duringIndexing: [Double] = []
    var idle: [Double] = []
    var hybridHits = 0
    var semanticHits = 0
    var questions = 0

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count - 1)).rounded())
        return sorted[max(0, min(sorted.count - 1, rank))]
    }

    static func summary(_ values: [Double]) -> String {
        String(format: "p50 %.1f / p95 %.1f / max %.1f ms (n=%d)", percentile(values, 0.5),
               percentile(values, 0.95), values.max() ?? 0, values.count)
    }

    var description: String {
        """
        bench[\(embedder)] revision \(revision), dimension \(dimension)
        bench[\(embedder)] indexing: \(embedded) of \(chunks) chunks in \(String(format: "%.1f", indexingSeconds)) s = \(String(format: "%.1f", Double(embedded) / max(indexingSeconds, 0.001))) chunks/s
        bench[\(embedder)] query during indexing: \(Self.summary(duringIndexing))
        bench[\(embedder)] query idle: \(Self.summary(idle))
        bench[\(embedder)] top-5 hit rate: hybrid \(hybridHits)/\(questions), semantic only \(semanticHits)/\(questions)
        """
    }
}

@Suite(.serialized)
struct BoardBenchmark {
    static let config = BoardBenchmarkConfig.current

    /// The (indexing, query) embedder pair for a name, or nil when not in this build.
    static func embedders(named name: String, config: BoardBenchmarkConfig)
        -> (any BoardTextEmbedding, any BoardTextEmbedding)? {
        // Granite is the only embedder.
        BoardBenchmarkEmbedders.extra(name, config)
    }

    /// A private copy of the benchmark journal holding only `board`, with vectors cleared.
    static func preparedCopy(of path: String, board: UUID) throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-board-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent("journal.sqlite").path
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        let queue = try DatabaseQueue(path: copy)
        try queue.write { db in
            try db.execute(sql: "DELETE FROM board_chunks WHERE boardID != ?", arguments: [board.uuidString])
            try db.execute(sql: "DELETE FROM board_chunks_fts WHERE rowid NOT IN (SELECT id FROM board_chunks)")
            try db.execute(sql: "UPDATE board_chunks SET embeddingRevision = NULL, embeddingDimension = NULL, vector = NULL")
        }
        try queue.close()
        return copy
    }

    static func milliseconds(_ duration: Duration) -> Double { BoardRetrievalTiming.milliseconds(duration) }

    @Test("board benchmark: indexing rate, query latency and top-5 hit rate", .enabled(if: config != nil),
          .timeLimit(.minutes(60)))
    func boardBenchmark() async throws {
        let config = try #require(Self.config)
        var results: [BoardBenchmarkResult] = []
        for name in config.embedders {
            guard let (indexEmbedder, queryEmbedder) = Self.embedders(named: name, config: config) else {
                Issue.record("embedder \(name) is not available")
                continue
            }
            results.append(try await Self.run(name: name, indexEmbedder: indexEmbedder,
                                              queryEmbedder: queryEmbedder, config: config))
        }
        print("\n" + results.map(\.description).joined(separator: "\n"))
    }

    static func run(name: String, indexEmbedder: any BoardTextEmbedding, queryEmbedder: any BoardTextEmbedding,
                    config: BoardBenchmarkConfig) async throws -> BoardBenchmarkResult {
        let path = try preparedCopy(of: config.journalPath, board: config.boardID)
        defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }
        let journal = try Journal(path: path)
        var result = BoardBenchmarkResult()
        result.embedder = name
        result.revision = queryEmbedder.revision
        result.chunks = try await journal.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM board_chunks") ?? 0
        }
        let service = BoardRetrievalService(store: journal, indexEmbedder: indexEmbedder,
                                            queryEmbedder: queryEmbedder, trace: { _ in })
        queryEmbedder.prepare()
        let retriever = BoardRetriever(store: journal, embedder: queryEmbedder, cache: service.cache, trace: { _ in })
        let questions = BoardBenchmarkQuestions.all
        let clock = ContinuousClock()

        // Indexing, with a question every quarter second the whole time.
        let started = clock.now
        service.warm(boardID: config.boardID)
        let drained = Task { await service.index.drain() }
        let queries = Task { () -> [Double] in
            var totals: [Double] = []
            var round = 0
            while !Task.isCancelled {
                let question = questions[round % questions.count]
                round += 1
                if let (_, timing) = try? await retriever.retrieveTimed(
                    boardID: config.boardID, query: question.spoken, maxPassages: 5) {
                    totals.append(Self.milliseconds(timing.total))
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            return totals
        }
        await drained.value
        result.indexingSeconds = Self.milliseconds(clock.now - started) / 1_000
        queries.cancel()
        result.duringIndexing = await queries.value
        let matrix = try journal.boardChunkVectors(boardID: config.boardID, revision: queryEmbedder.revision)
        result.embedded = matrix.ids.count
        result.dimension = matrix.dimension

        // Idle: every question three times, resident vectors.
        for _ in 0..<3 {
            for question in questions {
                let (_, timing) = try await retriever.retrieveTimed(
                    boardID: config.boardID, query: question.spoken, maxPassages: 5)
                result.idle.append(Self.milliseconds(timing.total))
            }
        }

        // Hit rate.
        result.questions = questions.count
        for question in questions {
            let passages = try await retriever.retrieve(boardID: config.boardID, query: question.spoken,
                                                        maxPassages: 5)
            let hybrid = passages.contains { question.hit($0.chunk) }
            var semantic = false
            if let vector = try queryEmbedder.queryVector(for: question.spoken) {
                let ids = BoardVectorMath.nearest(vector, in: matrix, k: 5).map(\.id)
                semantic = try journal.boardChunks(ids: ids).contains { question.hit($0) }
            }
            if hybrid { result.hybridHits += 1 }
            if semantic { result.semanticHits += 1 }
            print("bench[\(name)] \(hybrid ? "HIT " : "miss") \(semantic ? "HIT " : "miss") \(question.spoken)"
                  + " -> \(passages.first.map { $0.chunk.title } ?? "nothing")")
        }
        print(result)
        return result
    }
}
