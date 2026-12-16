import Foundation
@testable import KnowledgeBase
@testable import Decide
@testable import EmbeddingKit

/// Benchmark embedders: "granite" (CPU) and "granite-coreml", from CANVAS_RETRIEVAL_BENCH_MODEL_DIR or the app's model folder.
enum BoardBenchmarkEmbedders {
    static func extra(_ name: String, _ config: BoardBenchmarkConfig)
        -> (any BoardTextEmbedding, any BoardTextEmbedding)? {
        let provider: GraniteEmbedder.Provider
        switch name {
        case "granite": provider = .cpu
        case "granite-coreml": provider = .coreML
        default: return nil
        }
        let directory = config.modelDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let index = GraniteEmbedder(directory: directory, provider: provider)
        guard index.prepare() else { return nil }
        return (index, GraniteEmbedder(directory: directory, provider: provider))
    }
}

/// Thirty spoken questions about this repository with the sources on board 4DF492BB that answer them; a passage hits when its title or path contains an expected string.
enum BoardBenchmarkQuestions {
    static let all: [BenchQuestion] = [
        .init(spoken: "so what does this app actually do",
              expected: ["What does this app actually do", "What Canvas is now"]),
        .init(spoken: "how does the voice agent answer something without sending off a job",
              expected: ["without dispatching a job", "turn router"]),
        .init(spoken: "does the indexing respect my git ignore file",
              expected: ["gitignore"]),
        .init(spoken: "what happens when I hook a board up to a project",
              expected: ["connect a board to a project", "Deep project memory"]),
        .init(spoken: "what stops it from running something I never agreed to",
              expected: ["didn't agree to", "ConfirmationGate"]),
        .init(spoken: "what happens when the working memory gets too big",
              expected: ["working memory when it gets too big", "Working memory, the fact store"]),
        .init(spoken: "where would I add a new processor to the voice pipeline",
              expected: ["new processor", "frame pipeline"]),
        .init(spoken: "why can't canvas core just import GRDB",
              expected: ["import GRDB", "Package layout"]),
        .init(spoken: "how do I run the tests without waiting forever",
              expected: ["run the tests", "Testing the untestable"]),
        .init(spoken: "why doesn't codex ask me for permission halfway through like claude does",
              expected: ["Codex not ask me for permission", "permission broker"]),
        .init(spoken: "why is smart turn running on the CPU and not the neural engine",
              expected: ["Smart Turn running on CPU", "Speech models"]),
        .init(spoken: "how do I build it and run it",
              expected: ["How do I build and run it", "README.md"]),
        .init(spoken: "the app crashed at launch somewhere in core ML what is that",
              expected: ["crashed on launch inside CoreML", "launch guard"]),
        .init(spoken: "how does it find the claude sessions that are already running",
              expected: ["find the Claude sessions", "Session discovery"]),
        .init(spoken: "how does a brief actually get typed into a running terminal",
              expected: ["brief actually get into a running terminal", "Unix domain socket"]),
        .init(spoken: "how does it know when the agent is done",
              expected: ["know when the agent has finished", "Completion detection"]),
        .init(spoken: "is it safe to let it edit my settings json",
              expected: ["settings.json"]),
        .init(spoken: "how would I add a third agent harness",
              expected: ["add a new agent", "harness architecture"]),
        .init(spoken: "why does a lookup sometimes start from scratch instead of continuing",
              expected: ["start cold", "continues earlier work"]),
        .init(spoken: "how does board retrieval combine keyword search with meaning",
              expected: ["Native board retrieval", "native-board-retrieval"]),
        .init(spoken: "what's the difference between the journal and the settings store",
              expected: ["Two databases"]),
        .init(spoken: "how do the web islands get drawn on the canvas",
              expected: ["The board canvas", "openui-island"]),
        .init(spoken: "what does the archivist write down after a job finishes",
              expected: ["Deep project memory", "design-deep-project-memory"]),
        .init(spoken: "who decides that a turn needs background work",
              expected: ["turn router", "System One"]),
        .init(spoken: "how does barge in work when the speaker is playing",
              expected: ["barge-in", "speaker-barge-in"]),
        .init(spoken: "why can't the frame pipeline deadlock",
              expected: ["The frame pipeline"]),
        .init(spoken: "how does sim check test the voice loop without a person",
              expected: ["Testing the untestable", "sim-check"]),
        .init(spoken: "what did we find out about apple's sentence embedding",
              expected: ["apple-nlembedding", "native-retrieval-benchmark"]),
        .init(spoken: "what is jev and what do we use it for",
              expected: ["jev"]),
        .init(spoken: "what was the plan for the hands free conversation",
              expected: ["hands-free-conversation"]),
    ]
}

import Testing

/// Granite against IBM's Python reference (`Tests/Fixtures/granite/make_reference.py`); off unless CANVAS_GRANITE_MODEL_DIR is set. Also measures indexing and query speed.
/// CPU only: the Core ML provider fails to predict; set CANVAS_GRANITE_COREML=1 to try it.
@Suite(.serialized)
struct GraniteReferenceCheck {
    static let directory = ProcessInfo.processInfo.environment["CANVAS_GRANITE_MODEL_DIR"]
    static let providers: [GraniteEmbedder.Provider] =
        ProcessInfo.processInfo.environment["CANVAS_GRANITE_COREML"] == "1" ? [.cpu, .coreML] : [.cpu]

    struct Reference: Decodable {
        let revision: String
        let sentences: [String]
        let vectors: [[Float]]
        let ids: [[Int]]
    }

    static func root() -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            dir = dir.deletingLastPathComponent()
        }
        return dir
    }

    static func reference() throws -> Reference {
        let data = try Data(contentsOf: root().appendingPathComponent("Tests/Fixtures/granite/reference.json"))
        return try JSONDecoder().decode(Reference.self, from: data)
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

    @Test("Granite matches IBM's reference at cosine >= 0.999", .enabled(if: directory != nil), arguments: providers)
    func matchesReference(provider: GraniteEmbedder.Provider) throws {
        let reference = try Self.reference()
        #expect(reference.revision == GraniteEmbedder.spec.revision)
        let embedder = GraniteEmbedder(directory: URL(fileURLWithPath: try #require(Self.directory)), provider: provider)
        #expect(embedder.prepare())
        #expect(try embedder.tokenIDs(reference.sentences) == reference.ids, "the tokenizer agrees with Python's")
        let vectors = try embedder.vectors(for: reference.sentences).map { try #require($0) }
        let cosines = zip(vectors, reference.vectors).map { Self.cosine($0, $1) }
        print("granite reference check [\(provider)]: min cosine \(cosines.min() ?? 0), all \(cosines)")
        #expect(cosines.allSatisfy { $0 >= 0.999 })
        let queries = try reference.sentences.map { try #require(try embedder.queryVector(for: $0)) }
        #expect(zip(queries, reference.vectors).allSatisfy { Self.cosine($0, $1) >= 0.999 }, "no query prefix")
    }

    @Test("Granite speed on this Mac", .enabled(if: directory != nil), arguments: providers)
    func speed(provider: GraniteEmbedder.Provider) throws {
        let embedder = GraniteEmbedder(directory: URL(fileURLWithPath: try #require(Self.directory)), provider: provider)
        let clock = ContinuousClock()
        var started = clock.now
        #expect(embedder.prepare())
        let load = BoardRetrievalTiming.milliseconds(clock.now - started)
        // Real chunks: the repository's docs, cut the way the index cuts them.
        let files = (FileManager.default.enumerator(at: Self.root().appendingPathComponent("docs"),
                                                    includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "md" } ?? []).sorted { $0.path < $1.path }
        var chunks: [String] = []
        for file in files where chunks.count < 256 {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            chunks += BoardChunker.standard.chunks(text)
        }
        chunks = Array(chunks.prefix(256))
        _ = try embedder.vectors(for: Array(chunks.prefix(4)))
        started = clock.now
        for start in stride(from: 0, to: chunks.count, by: 32) {
            _ = try embedder.vectors(for: Array(chunks[start..<min(start + 32, chunks.count)]))
        }
        let seconds = BoardRetrievalTiming.milliseconds(clock.now - started) / 1_000
        var queries: [Double] = []
        for question in BoardBenchmarkQuestions.all {
            let queryStarted = clock.now
            _ = try embedder.queryVector(for: question.spoken)
            queries.append(BoardRetrievalTiming.milliseconds(clock.now - queryStarted))
        }
        let average = chunks.map(\.count).reduce(0, +) / max(chunks.count, 1)
        print("granite speed [\(provider)]: load \(Int(load)) ms; indexing \(chunks.count) chunks (avg \(average) chars) in "
              + String(format: "%.1f s = %.1f chunks/s; ", seconds, Double(chunks.count) / seconds)
              + "one query \(BoardBenchmarkResult.summary(queries))")
    }
}
