import Foundation
import Testing
@testable import Base
@testable import Work

/// Architecture pack: the `graph` and `docs` quick sources a board's folder gives.
@Suite(.serialized)
struct CodebaseQuickSourcesTests {

    @Test("graph and docs quick sources return text for a folder")
    func quickSourceGraphAndDocsReturnText() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("qs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Sources/A"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "x\n".write(to: folder.appendingPathComponent("Sources/A/a.swift"), atomically: true, encoding: .utf8)
        try "Read `Missing`.".write(to: folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let graph = try #require(CodebaseQuickSources.graph(folder: folder.path, cap: 6_000))
        #expect(graph.hasPrefix("Graph tier: "))
        let docs = try #require(CodebaseQuickSources.docs(folder: folder.path, cap: 6_000))
        #expect(docs.contains("README.md"))
        // A second read within the cache window gives the same text.
        #expect(CodebaseQuickSources.graph(folder: folder.path, cap: 6_000) == graph)
    }
}
