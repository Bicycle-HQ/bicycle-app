import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Work
@testable import TestSupport

// VOI-149: the Talk gate while a board's context loads. The seed that once
// set the board's context was removed after VOI-202; a new board's L1 is
// written by BoardMemoryWriter (BoardMemoryAtCreationTests).
//
// VOI-221: the repository map starts when the board is created, alongside
// the first L1, and no project overview is written at creation.

/// A `BoardDocumentStore` in memory.
private final class GateDocuments: BoardDocumentStore, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [String: BoardDocument] = [:]

    func upsertBoardDocument(_ document: BoardDocument) throws {
        lock.lock(); defer { lock.unlock() }
        rows["\(document.boardID)|\(document.kind.rawValue)|\(document.docID)"] = document
    }

    func boardDocuments(boardID: UUID, kind: BoardDocumentKind?) throws -> [BoardDocument] {
        lock.lock(); defer { lock.unlock() }
        return rows.values.filter { $0.boardID == boardID && (kind == nil || $0.kind == kind) }
    }

    func removeBoardDocuments(boardID: UUID, kind: BoardDocumentKind, docIDs: [String]) throws {
        lock.lock(); defer { lock.unlock() }
        for docID in docIDs { rows["\(boardID)|\(kind.rawValue)|\(docID)"] = nil }
    }
}

@Suite("BoardContextState — Talk is held while a board's context loads")
struct BoardContextGateTests {

    @Test("loading turns a ready control into Loading context…; ready leaves it alone")
    func readiness() {
        #expect(BoardContextState.readiness(.ready, context: .loading) == .preparing("Loading context…"))
        #expect(BoardContextState.readiness(.ready, context: .ready) == .ready)
        #expect(BoardContextState.readiness(.preparing("Models"), context: .ready) == .preparing("Models"))
        #expect(BoardContextState.readiness(.unavailable("No mic"), context: .loading) == .unavailable("No mic"))
        let idle = ConversationPresentation()
        #expect(!idle.control(readiness: BoardContextState.readiness(.ready, context: .loading)).isEnabled)
        #expect(idle.control(readiness: BoardContextState.readiness(.ready, context: .ready)).isEnabled)
    }

    @Test("the hotkey starts no conversation while loading, but still stops a live one")
    func hotkey() {
        #expect(!BoardContextState.loading.hotkeyMayToggle(conversationLive: false))
        #expect(BoardContextState.loading.hotkeyMayToggle(conversationLive: true))
        #expect(BoardContextState.ready.hotkeyMayToggle(conversationLive: false))
    }

    // MARK: - Talk opens at half the document chunks (VOI-221, owner 2026-09-29)

    @Test("Talk waits for L1 and half the document chunks; module entries and records never hold it")
    func talkAtHalfTheDocuments() {
        // Records (L2), module entries and the overview are in `total`; only
        // document chunks count toward the share.
        var p = BoardEmbeddingProgress(l2Total: 100, l2Embedded: 0, total: 2_000, embedded: 400,
                                       documentChunks: 1_000, documentChunksEmbedded: 400)
        #expect(!p.talkReady, "400 of 1,000 document chunks")
        #expect(BoardContextState.combined(memory: .ready, index: p) == .loading)
        p.documentChunksEmbedded = 500
        #expect(p.talkReady, "500 of 1,000 document chunks, with L2 records still embedding")
        #expect(BoardContextState.combined(memory: .ready, index: p) == .ready)
        p.keywordIndexPending = true
        #expect(!p.talkReady)
        #expect(BoardContextState.combined(memory: .ready, index: p) == .loading)
    }

    @Test("a folder with no documents, or no embedding model, opens Talk on L1 alone")
    func noDocuments() {
        let empty = BoardEmbeddingProgress(l2Total: 0, l2Embedded: 0, total: 0, embedded: 0)
        #expect(empty.talkReady)
        // VOI-221 task 13: module entries are L2; still no document chunks.
        let modulesOnly = BoardEmbeddingProgress(l2Total: 50, l2Embedded: 0, total: 50, embedded: 0)
        #expect(modulesOnly.talkReady, "module entries alone never hold Talk")
        var noModel = BoardEmbeddingProgress(l2Total: 0, l2Embedded: 0, total: 10, embedded: 0,
                                             documentChunks: 10, documentChunksEmbedded: 0)
        noModel.semanticAvailable = false
        #expect(noModel.documentShare == 1)
        #expect(noModel.talkReady)
    }

    @Test("a board first indexed when it opened does not wait for its documents")
    func backgroundBoardDoesNotWait() {
        var p = BoardEmbeddingProgress(l2Total: 0, l2Embedded: 0, total: 10, embedded: 0,
                                       documentChunks: 10, documentChunksEmbedded: 0)
        p.holdsTalk = false
        #expect(BoardContextState.combined(memory: .ready, index: p) == .ready)
    }

    @Test("the progress line counts documents until Talk opens, then indexes in the background")
    func progressLine() {
        let loading = BoardEmbeddingProgress(l2Total: 10, l2Embedded: 0, total: 1_200, embedded: 300,
                                             l2Files: 2, docFiles: 30,
                                             documentChunks: 1_000, documentChunksEmbedded: 300,
                                             documentFiles: 1_250, documentFilesDone: 12)
        #expect(loading.line == "Loading knowledge base · 12 of 1,250 documents")
        let talking = BoardEmbeddingProgress(l2Total: 10, l2Embedded: 0, total: 1_200, embedded: 600,
                                             l2Files: 2, l2FilesDone: 0, docFiles: 1_300, docFilesDone: 700,
                                             documentChunks: 1_000, documentChunksEmbedded: 600,
                                             documentFiles: 1_250, documentFilesDone: 700)
        #expect(talking.line == "Indexing project docs in the background · 700 of 1,302 files")
        let done = BoardEmbeddingProgress(l2Total: 10, l2Embedded: 10, total: 1_200, embedded: 1_200,
                                          documentChunks: 1_000, documentChunksEmbedded: 1_000)
        #expect(done.line == nil)
    }

    @MainActor
    @Test("the first L1 holds Talk even when half the documents are embedded; after it, the document share decides")
    func firstL1StillHolds() async throws {
        let rig = try MapRig()
        rig.runner.held = true
        let board = rig.create()
        #expect(await eventually { rig.manager.boardMemoryWriting.contains(board.id) })
        let ready = BoardEmbeddingProgress(l2Total: 0, l2Embedded: 0, total: 10, embedded: 10,
                                           documentChunks: 10, documentChunksEmbedded: 10)
        #expect(ready.talkReady)
        rig.manager.boardIndexProgressChanged(ready, boardID: board.id)
        #expect(rig.manager.contextState(for: board.id) == .loading, "the first L1 is still written")

        rig.runner.held = false
        #expect(await eventually { !rig.manager.boardMemoryWriting.contains(board.id) })
        let short = BoardEmbeddingProgress(l2Total: 0, l2Embedded: 0, total: 10, embedded: 4,
                                           documentChunks: 10, documentChunksEmbedded: 4)
        rig.manager.boardIndexProgressChanged(short, boardID: board.id)
        #expect(rig.manager.contextState(for: board.id) == .loading, "4 of 10 document chunks")
        rig.manager.boardIndexProgressChanged(ready, boardID: board.id)
        #expect(rig.manager.contextState(for: board.id) == .ready)
    }

    /// A manager whose first L1 runs on `runner`, with RAG on, and a folder
    /// with one source file.
    @MainActor
    private struct MapRig {
        let manager: SessionManager
        let runner: HeldRunner
        let archivistRunner: BoardMemoryRunner
        let repo: String
        let cancelMap: MapCancelOnExit

        init() throws {
            func scratch(_ name: String) throws -> URL {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("gate-\(name)-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            }
            let runner = HeldRunner()
            let archivistRunner = BoardMemoryRunner(answer: BoardMemoryRunner.markdown("# Overview\n\nThe overview."))
            let store = FactStore(directory: try scratch("facts"), boardsDirectory: try scratch("boards"))
            let wiring = WorkingMemoryWiring(
                config: { WorkingMemoryConfig(retrievalEnabled: true) },
                route: { _ in nil },
                project: { _ in "" },
                transcriptPath: { _, _ in nil },
                transport: UnusedModel(),
                boardDocuments: GateDocuments(),
                archivistRunner: archivistRunner.closure,
                archivistDirectory: try scratch("archive"),
                boardMemoryPlan: { board in
                    ArchivistPlan(harness: .claude, model: "claude-opus-5-5", repoPath: board?.cwd)
                },
                boardMemoryRunner: runner.closure
            )
            manager = SessionManager(boardStore: BoardStore(directory: try scratch("store")),
                                     facts: FactStorePass(store: store, cache: MetadataCache(directory: try scratch("repos"))),
                                     workingMemory: wiring, memoryStore: store)
            repo = try scratch("repo").path
            try "# Repo\n\nA project.".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
            try "struct Engine {}\n".write(toFile: repo + "/Engine.swift", atomically: true, encoding: .utf8)
            self.runner = runner
            self.archivistRunner = archivistRunner
            cancelMap = MapCancelOnExit(manager.kbScheduler)
        }

        func create() -> Board {
            manager.createBoard(name: "b", cwd: repo, target: Board.headless(name: "b", cwd: repo, agent: .claude).target)
        }

        /// Waits off the cooperative pool and off the main actor, which the
        /// map's runs call back into.
        func drainMap() async -> Bool {
            guard let map = manager.kbScheduler else { return false }
            return await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: map.drain(timeout: 20)) }
            }
        }
    }

    /// Records every run and answers it with an L1; while `held`, each run
    /// waits on a condition until released or cancelled.
    final class HeldRunner: @unchecked Sendable {
        private let condition = NSCondition()
        private var recorded: [ArchivistRunRequest] = []
        private var holding = false
        var held: Bool {
            get { condition.lock(); defer { condition.unlock() }; return holding }
            set { condition.lock(); holding = newValue; condition.broadcast(); condition.unlock() }
        }
        var requests: [ArchivistRunRequest] { condition.lock(); defer { condition.unlock() }; return recorded }
        var closure: ArchivistRunning {
            { [self] request in
                condition.lock()
                recorded.append(request)
                while holding, request.cancellation?.isCancelled != true {
                    condition.wait(until: Date().addingTimeInterval(0.05))
                }
                condition.unlock()
                return .success(FakeJSON.encode(["markdown": "# Project\n\nThe L1 (`Engine.swift:1`)."]))
            }
        }
    }

    enum FakeJSON {
        static func encode(_ object: [String: String]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
    }

    @MainActor
    private func eventually(_ seconds: TimeInterval = 10, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }
}
