import Foundation
import Testing
@testable import KnowledgeBase
@testable import EmbeddingKit

// Granite behind `BoardTextEmbedding`, downloaded through the Models flow. No test here loads the real model.

struct LocalEmbedderTests {
    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("local-model-\(UUID().uuidString)")
    }

    /// An embedder whose availability a test switches.
    final class Switchable: BoardTextEmbedding, @unchecked Sendable {
        let revision: String
        let value: Float
        private let lock = NSLock()
        private var available: Bool
        private(set) var queries: [String] = []
        init(revision: String, value: Float, available: Bool) {
            self.revision = revision
            self.value = value
            self.available = available
        }
        func makeAvailable() { lock.withLock { available = true } }
        var isReady: Bool { lock.withLock { available } }
        func prepare() -> Bool { lock.withLock { available } }
        func vector(for text: String) throws -> [Float]? { [value, 0] }
        func queryVector(for text: String) throws -> [Float]? {
            lock.withLock { queries.append(text) }
            return [value, 1]
        }
    }

    // MARK: - The model, pinned

    @Test("granite-embedding-97m-multilingual-r2: the int8 ONNX export, CLS pooling, 384 dimensions, no query prefix, pinned")
    func graniteSpec() {
        let spec = GraniteEmbedder.spec
        #expect(spec.repository == "onnx-community/granite-embedding-97m-multilingual-r2-ONNX")
        #expect(spec.revision == "536a9f241cb3f02a9c5995a1e708c784bd274859")
        #expect(Set(spec.files).isSuperset(of: ["onnx/model_int8.onnx", "tokenizer.json", "tokenizer_config.json"]))
        #expect(GraniteEmbedder.dimension == 384)
        #expect(GraniteEmbedder.maxTokens == 512)
    }

    @Test("the embedder's revision names the model revision and the execution provider does not change it")
    func revisionNamesModelRevision() {
        let cpu = GraniteEmbedder(directory: Self.temporaryDirectory(), provider: .cpu)
        let coreML = GraniteEmbedder(directory: Self.temporaryDirectory(), provider: .coreML)
        #expect(cpu.revision.contains("536a9f241cb3"))
        #expect(cpu.revision.hasPrefix("granite-97m-multilingual-r2-int8"))
        #expect(cpu.revision == coreML.revision)
    }

    @Test("with no files on disk the model is not ready and never loads")
    func missingModelIsUnavailable() throws {
        let embedder = GraniteEmbedder(directory: Self.temporaryDirectory())
        #expect(!embedder.isReady)
        #expect(!embedder.prepare())
        #expect(try embedder.vector(for: "anything") == nil)
        #expect(try embedder.queryVector(for: "anything") == nil)
    }

    @Test("a query is embedded exactly like a passage: no prefix")
    func noQueryPrefix() {
        #expect(GraniteEmbedder.queryText("  where is the journal  ") == "where is the journal")
    }

    @Test("token ids are cut to 512 with the closing token kept, and a batch pads with the pad id")
    func batchShape() {
        let long = [GraniteEmbedder.clsToken] + [Int](repeating: 7, count: 600) + [GraniteEmbedder.sepToken]
        let cut = GraniteEmbedder.truncated(long)
        #expect(cut.count == 512)
        #expect(cut.first == GraniteEmbedder.clsToken)
        #expect(cut.last == GraniteEmbedder.sepToken)
        let batch = GraniteEmbedder.padded([[1, 2, 3], [4]])
        #expect(batch.ids == [1, 2, 3, 4, GraniteEmbedder.padToken, GraniteEmbedder.padToken])
        #expect(batch.mask == [1, 1, 1, 1, 0, 0])
        #expect(batch.length == 3)
    }

    // MARK: - Download

    @Test("a model is complete only when every file is there and none is partial")
    func completeness() throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spec = LocalModelSpec(id: "m", displayName: "M", repository: "o/m", revision: "abc",
                                  files: ["a.json", "b.bin"], approximateBytes: 10)
        let model = LocalModelFiles(spec: spec, directory: directory)
        #expect(!model.isComplete)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: directory.appendingPathComponent("a.json"))
        #expect(!model.isComplete)
        try Data([1]).write(to: directory.appendingPathComponent("b.bin"))
        #expect(model.isComplete)
        try Data([1]).write(to: directory.appendingPathComponent("b.bin.partial"))
        #expect(!model.isComplete)
    }

    @Test("download fetches each file at the pinned revision into the model's folder")
    func downloadFetchesPinnedFiles() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spec = LocalModelSpec(id: "m", displayName: "M", repository: "o/m", revision: "abc",
                                  files: ["a.json", "sub/b.bin"], approximateBytes: 10)
        let model = LocalModelFiles(spec: spec, directory: directory)
        let fetched = URLLog()
        try await model.download { url, destination in
            fetched.append(url)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(url.lastPathComponent.utf8).write(to: destination)
        }
        #expect(fetched.all.map(\.absoluteString) == [
            "https://huggingface.co/o/m/resolve/abc/a.json",
            "https://huggingface.co/o/m/resolve/abc/sub/b.bin",
        ])
        #expect(model.isComplete)
        model.delete()
        #expect(!model.isComplete)
    }

    final class URLLog: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        func append(_ url: URL) { lock.withLock { urls.append(url) } }
        var all: [URL] { lock.withLock { urls } }
    }
}
