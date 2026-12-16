import Foundation
import Testing
import Base
import KnowledgeBase
import Work
import GRDB
@testable import JournalKit

// Every document in a board's project is in its retrieval index and stays current. Each test indexes a temp git repository with `ConceptEmbedder`.

struct ProjectDocumentIndexTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-0000000D0C5A")!

    /// A temp folder with the given files, `git init`-ed and staged when `git` is true.
    static func fixture(_ files: [String: String], git: Bool = true, untracked: [String: String] = [:]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("docs-fixture-\(UUID().uuidString)", isDirectory: true)
        for (path, text) in files { try write(text, to: path, in: root) }
        if git {
            try run(["git", "init", "-q"], in: root)
            try run(["git", "add", "-A"], in: root)
        }
        for (path, text) in untracked { try write(text, to: path, in: root) }
        return root
    }

    static func write(_ text: String, to path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func run(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }

    static func index(_ journal: Journal) -> BoardRetrievalIndex {
        BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
    }

    static func chunkIDs(_ journal: Journal) throws -> [String: [Int64]] {
        try journal.queue.read { db in
            var ids: [String: [Int64]] = [:]
            for row in try Row.fetchAll(db, sql: """
            SELECT sourceID, id FROM board_chunks WHERE boardID = ? ORDER BY id
            """, arguments: [board.uuidString]) {
                ids[row["sourceID"], default: []].append(row["id"])
            }
            return ids
        }
    }

    static let standardFiles: [String: String] = [
        "README.md": "# Fixture\n\nThe fixture project explains the capture path.",
        "CHANGELOG": "Version 2 moved the ring buffer.",
        "docs/design.md": "# Design\n\nThe echo canceller runs before recognition.",
        "docs/notes.txt": "Plain notes about latency.",
        "docs/guide.rst": "Guide\n=====\n\nHow to run it.",
        "docs/spec.adoc": "= Spec\n\nThe spec.",
        "docs/page.mdx": "# Page\n\nAn MDX page.",
        "docs/long.markdown": "# Long\n\nA markdown file with the long extension.",
        "LICENSE.md": "MIT License, not a project document.",
        "LICENSE": "MIT License.",
        "Sources/main.swift": "print(\"code is not a document\")",
        "third_party/lib/README.md": "# Vendored\n\nNot ours.",
        "node_modules/pkg/README.md": "# Package\n\nNot ours.",
        "Vendor/thing/notes.md": "Not ours.",
        ".build/debug/notes.md": "Build output.",
        "ignored.md": "Ignored by git.",
        ".gitignore": "ignored.md\n",
    ]

    // MARK: - Which files

    @Test("the indexed set is git's file list, with ignored, vendored, oversized, license and code files left out")
    func indexedSetMatchesGit() async throws {
        var files = Self.standardFiles
        files["docs/huge.md"] = String(repeating: "x", count: 600 * 1_024)
        let root = try Self.fixture(files, untracked: ["docs/new-untracked.md": "# New\n\nWritten by a job."])
        defer { try? FileManager.default.removeItem(at: root) }

        let expected = [
            "CHANGELOG", "README.md", "docs/design.md", "docs/guide.rst", "docs/long.markdown",
            "docs/new-untracked.md", "docs/notes.txt", "docs/page.mdx", "docs/spec.adoc",
        ]
        #expect(ProjectDocuments.paths(repoPath: root.path) == expected)

        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = Self.index(journal)
        index.scanDocuments(boardID: Self.board, repoPath: root.path)
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc) == expected.map { "doc:\($0)" })
    }

    @Test("a folder that is not a git repository is walked with the same filters")
    func nonGitFolderIsWalked() throws {
        let root = try Self.fixture(Self.standardFiles, git: false)
        defer { try? FileManager.default.removeItem(at: root) }
        // No git, so nothing is ignored: `ignored.md` is a document here.
        #expect(ProjectDocuments.paths(repoPath: root.path) == [
            "CHANGELOG", "README.md", "docs/design.md", "docs/guide.rst", "docs/long.markdown",
            "docs/notes.txt", "docs/page.mdx", "docs/spec.adoc", "ignored.md",
        ])
    }

    @Test("a document source carries its path, first heading, file time and full text")
    func sourceShape() throws {
        let root = try Self.fixture(["docs/design.md": "Intro line.\n\n# Echo design\n\nBody.", "CHANGELOG": "v1"])
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = ProjectDocuments.sources(boardID: Self.board, repoPath: root.path)
        let design = try #require(sources.first { $0.sourceID == "doc:docs/design.md" })
        #expect(design.kind == .doc)
        #expect(design.title == "Echo design")
        #expect(design.locator == "docs/design.md")
        #expect(design.provenance == root.appendingPathComponent("docs/design.md").path)
        #expect(design.text == "Intro line.\n\n# Echo design\n\nBody.")
        let modified = try FileManager.default.attributesOfItem(
            atPath: design.provenance)[.modificationDate] as? Date
        #expect(design.recordedAt == modified)
        let changelog = try #require(sources.first { $0.sourceID == "doc:CHANGELOG" })
        #expect(changelog.title == "CHANGELOG", "no heading: the file name")
    }

    // MARK: - Staying current

    @Test("editing one file re-chunks only that file; deleting a file removes its chunks")
    func rescanTouchesOnlyChanges() async throws {
        let root = try Self.fixture(Self.standardFiles)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = Self.index(journal)
        index.scanDocuments(boardID: Self.board, repoPath: root.path)
        await index.drain()
        let before = try Self.chunkIDs(journal)

        try Self.write("# Design\n\nThe echo canceller now runs after recognition.", to: "docs/design.md", in: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("docs/notes.txt"))
        index.scanDocuments(boardID: Self.board, repoPath: root.path)
        await index.drain()
        let after = try Self.chunkIDs(journal)

        #expect(after["doc:docs/notes.txt"] == nil, "a deleted file leaves the index")
        #expect(after["doc:docs/design.md"] != nil)
        #expect(after["doc:docs/design.md"] != before["doc:docs/design.md"], "the edited file was re-chunked")
        for (source, ids) in after where source != "doc:docs/design.md" {
            #expect(before[source] == ids, "\(source) was not rewritten")
        }
    }

    @Test("board open indexes the project's documents after the older memory table")
    func warmIndexesDocuments() async throws {
        let root = try Self.fixture(["docs/design.md": "# Design\n\nThe echo canceller."])
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = Self.index(journal)
        index.warm(boardID: Self.board, repoPath: root.path)
        await index.drain()
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc) == ["doc:docs/design.md"])
        let passages = try await BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: index.cache,
                                                trace: { _ in })
            .retrieve(boardID: Self.board, query: "where does the echo canceller run")
        #expect(passages.first?.chunk.kind == .doc)
    }

    // MARK: - Headings travel with chunks

    @Test("a chunk from the middle of a long document carries its path and heading chain")
    func headingChainInMiddleChunk() async throws {
        let body = (1...40).map { "Sentence \($0) says one more thing about fusing the two lanes." }
            .joined(separator: " ")
        let text = "# Retrieval\n\nOpening words.\n\n## Design\n\n### Query\n\n\(body)\n\n## Later\n\nThe end."
        let root = try Self.fixture(["docs/llm-wiki/topics/x.md": text])
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = Self.index(journal)
        index.scanDocuments(boardID: Self.board, repoPath: root.path)
        await index.drain()

        let ids = try Self.chunkIDs(journal)["doc:docs/llm-wiki/topics/x.md"] ?? []
        let chunks = try journal.boardChunks(ids: ids).sorted { $0.ordinal < $1.ordinal }
        #expect(chunks.count >= 3)
        let middle = try #require(chunks.first { $0.text.contains("Sentence 20 says") })
        #expect(middle.ordinal > 0)
        #expect(middle.embeddingText.contains("docs/llm-wiki/topics/x.md › Design › Query"))
        let last = try #require(chunks.last)
        #expect(last.embeddingText.contains("docs/llm-wiki/topics/x.md › Later"))
    }

    @Test("the headed chunker labels every chunk and keeps the text whole")
    func headedChunker() {
        let chunks = BoardChunker.standard.headedChunks(
            "# Title\n\nIntro.\n\n## A\n\nAlpha.\n\n### B\n\nBeta.", label: "doc.md", omittingTitle: "Title")
        #expect(!chunks.isEmpty)
        #expect(chunks.allSatisfy { $0.hasPrefix("doc.md") })
        let joined = chunks.joined(separator: "\n")
        for word in ["Intro.", "Alpha.", "Beta."] { #expect(joined.contains(word)) }
    }

    // MARK: - After a job

    @Test("a finished job on a board with a repository rescans its documents; the writer still records it")
    func finishedJobRescansDocuments() async throws {
        let root = try Self.fixture(["docs/design.md": "# Design\n\nThe echo canceller."])
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try Journal.inMemory()
        try journal.markBoardIndexed(boardID: Self.board)  // a board created now
        let index = Self.index(journal)
        let base = RecordingWriter()
        let pass = JobFollowUpPass(base: base, index: index)
        let job = BackgroundJobResult(boardID: Self.board, jobID: "job-1", brief: "Look", sessionID: "s1",
                                      repoPath: root.path, finishedAt: Date(), content: .typed(message: "done"))
        let recorded = Box<JobRecordOutcome?>(nil)
        pass.recordJobFinished(job) { recorded.value = $0 }
        await index.drain()
        #expect(base.jobs.map(\.jobID) == ["job-1"])
        #expect(recorded.value == .saved)
        #expect(try journal.boardSourceIDs(boardID: Self.board, kind: .doc) == ["doc:docs/design.md"])
    }
}

/// A fact writer that records what reached it and completes `.saved`.
final class RecordingWriter: FactStoreDraining, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [BackgroundJobResult] = []
    var jobs: [BackgroundJobResult] { lock.lock(); defer { lock.unlock() }; return recorded }

    func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                          at: Date) -> FactStorePass.PassResult { .init() }
    func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                     at: Date) -> FactStorePass.PassResult { .init() }
    func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        lock.lock(); recorded.append(job); lock.unlock()
        completion(.saved)
    }
    func drain(timeout: TimeInterval) -> Bool { true }
}

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
