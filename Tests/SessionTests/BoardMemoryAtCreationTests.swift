import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Work
@testable import TestSupport

// VOI-202: when a board is created the memory manager reads the folder and
// writes the detailed L1, with sections chosen for what the folder holds.
// Talk waits for it ("Loading context…", with "Updating knowledge base…" as its
// progress). No repository seed runs, on creation or on open. A failed write is retried once
// (VOI-218); if it fails again, L1 stays as it is, Talk opens anyway, the trace says why and
// Activity shows it. Existing boards keep their L1. The project overview is the
// RAG path's and is written only with the switch on, by the repository map's
// reduce or by Rewrite project overview, never at creation (VOI-221). Stub runners, temp
// directories; no agent CLI runs.

/// An agent run that answers with a scripted result, optionally held until
/// the test opens it.
final class BoardMemoryRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [ArchivistRunRequest] = []
    private let answer: Result<String, ArchivistRunError>
    let gate: DispatchSemaphore?

    init(answer: Result<String, ArchivistRunError>, gated: Bool = false) {
        self.answer = answer
        self.gate = gated ? DispatchSemaphore(value: 0) : nil
    }

    var requests: [ArchivistRunRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    var closure: ArchivistRunning {
        { [self] request in
            lock.lock(); _requests.append(request); lock.unlock()
            // A cancelled run (the test's map, cancelled at its end) stops
            // waiting, so no held run outlives its test.
            if let gate {
                while gate.wait(timeout: .now() + 0.05) == .timedOut {
                    if request.cancellation?.isCancelled == true { return .failure(.launchFailed("cancelled")) }
                }
            }
            return answer
        }
    }

    static func markdown(_ text: String) -> Result<String, ArchivistRunError> {
        let data = try! JSONSerialization.data(withJSONObject: ["markdown": text])
        return .success(String(decoding: data, as: UTF8.self))
    }
}

/// Cancels every knowledge base run of a test when the test's rig goes
/// away, so a run does not outlive its test and hold threads the next
/// tests need.
final class MapCancelOnExit: @unchecked Sendable {
    let map: KnowledgeBaseScheduler?
    init(_ map: KnowledgeBaseScheduler?) { self.map = map }
    deinit { map?.cancelAll() }
}

/// Labels of the processes launched while a test watches.
final class LaunchLabels: @unchecked Sendable {
    private let lock = NSLock()
    private var _labels: [String] = []
    var labels: [String] { lock.lock(); defer { lock.unlock() }; return _labels }
    func append(_ label: String) { lock.lock(); _labels.append(label); lock.unlock() }
}

/// A `BoardDocumentStore` in memory.
private final class Documents: BoardDocumentStore, @unchecked Sendable {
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

@MainActor
@Suite("Board memory written at creation (VOI-202)")
struct BoardMemoryAtCreationTests {
    static let detailed = "# Project\n\n## What it is\n\nA detailed L1 with every section."

    private func scratch(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("l1-create-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private struct Rig {
        let manager: SessionManager
        let store: FactStore
        let runner: BoardMemoryRunner
        let archivistRunner: BoardMemoryRunner
        let documents: Documents
        let repo: String
        let repos: URL
        let cancelMap: MapCancelOnExit
    }

    /// `settings`, when given, replaces `plan`: every knowledge base run is
    /// planned from them as the app plans it (VOI-221 Task 15).
    private func rig(_ runner: BoardMemoryRunner, retrieval: Bool = false,
                     plan: ArchivistPlan? = ArchivistPlan(harness: .claude, model: "claude-opus-5", repoPath: nil),
                     settings: VoiceTuningSettings? = nil)
        throws -> Rig {
        let store = FactStore(directory: try scratch("facts"), boardsDirectory: try scratch("boards"))
        let repos = try scratch("repos")
        let documents = Documents()
        let archivistRunner = BoardMemoryRunner(answer: BoardMemoryRunner.markdown("# Overview\n\nThe overview."))
        let wiring = WorkingMemoryWiring(
            config: { WorkingMemoryConfig(retrievalEnabled: retrieval) },
            route: { _ in nil },
            project: { _ in "" },
            transcriptPath: { _, _ in nil },
            transport: UnusedModel(),
            boardDocuments: documents,
            archivistRunner: archivistRunner.closure,
            archivistDirectory: try scratch("archive"),
            boardMemoryPlan: { board in
                if let settings { return board.flatMap { ArchivistPlan.boardMemory(settings: settings, board: $0) } }
                return plan.map { ArchivistPlan(harness: $0.harness, model: $0.model, repoPath: board?.cwd) }
            },
            boardMemoryRunner: runner.closure
        )
        let manager = SessionManager(boardStore: BoardStore(directory: try scratch("store")),
                                     facts: FactStorePass(store: store, cache: MetadataCache(directory: repos)),
                                     workingMemory: wiring, memoryStore: store)
        let repo = try scratch("repo").path
        try "# Repo\n\nA project.".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        return Rig(manager: manager, store: store, runner: runner, archivistRunner: archivistRunner,
                   documents: documents, repo: repo, repos: repos, cancelMap: MapCancelOnExit(manager.kbScheduler))
    }

    private func create(_ rig: Rig) -> Board {
        rig.manager.createBoard(name: "b", cwd: rig.repo,
                                target: Board.headless(name: "b", cwd: rig.repo, agent: .claude).target)
    }

    @Test("a new board's L1 is written by the memory manager from the folder, with sections chosen for it")
    func writtenAtCreation() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)))
        let board = create(rig)
        #expect(await eventually { (try? rig.store.load(boardID: board.id))?.disk == Self.detailed })
        let request = try #require(rig.runner.requests.first)
        #expect(rig.runner.requests.count == 1)
        #expect(request.cwd == rig.repo)
        #expect(request.harness == .claude)
        #expect(request.model == "claude-opus-5")
        for phrase in ["A code project", "Research material", "Anything else", "likely next questions",
                       "8,000 tokens"] {
            #expect(request.prompt.contains(phrase), "\(phrase)")
        }
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })
        #expect(rig.manager.seedLines.lines.contains { $0.contains("board memory written board=\(board.id.uuidString)") })
        #expect(!rig.manager.seedLines.lines.contains { $0.contains("seed started") })
    }

    @Test("Talk waits while the L1 is written, and the board says so")
    func talkWaits() async throws {
        let runner = BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed), gated: true)
        let rig = try rig(runner)
        let board = create(rig)
        #expect(await eventually { !runner.requests.isEmpty })
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(rig.manager.contextState(for: board.id) == .loading)
        #expect(rig.manager.boardMemoryLine(for: board.id) == "Updating knowledge base…")
        runner.gate?.signal()
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })
        #expect(rig.manager.boardMemoryLine(for: board.id) == nil)
        #expect(try rig.store.load(boardID: board.id)?.disk == Self.detailed)
    }

    @Test("a failed write is retried exactly once; a second failure leaves L1 as it is, opens Talk and shows in Activity")
    func failureRetriedOnce() async throws {
        let rig = try rig(BoardMemoryRunner(answer: .failure(.timedOut(seconds: 1_200))))
        let board = create(rig)
        #expect(await eventually { rig.manager.log.contains { $0.title == "Knowledge base not written" } })
        let row = try #require(rig.manager.log.first { $0.title == "Knowledge base not written" })
        #expect(row.detail.contains("said nothing for 1200s"))
        let failed = rig.manager.seedLines.lines.filter { $0.contains("board memory failed board=\(board.id.uuidString)") }
        #expect(failed.count == 2, "one failure, one retry")
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(try rig.store.readMemoryRecord(boardID: board.id) == nil, "L1 is left as it is: none")
        #expect(rig.runner.requests.count == 2, "retried exactly once")
    }

    @Test("a board whose memory model has no agent to read the folder keeps its L1 and opens Talk")
    func noPlan() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)), plan: nil)
        let board = create(rig)
        #expect(await eventually {
            rig.manager.seedLines.lines.contains { $0.contains("board memory failed board=\(board.id.uuidString)") }
        })
        #expect(rig.runner.requests.isEmpty)
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })
    }

    @Test("an existing board without an L1 row is not seeded when it opens")
    func existingBoardWithoutRowNotSeeded() async throws {
        let rig = try rig(BoardMemoryRunner(answer: .failure(.binaryNotFound("claude"))))
        let board = create(rig)
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })
        rig.manager.selectedSessionID = nil
        rig.manager.selectedSessionID = board.id.uuidString
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(try rig.store.readMemoryRecord(boardID: board.id) == nil)
        #expect(rig.manager.contextState(for: board.id) == .ready)
    }

    /// VOI-221: the Haiku fact seed is gone. Selecting a board with a folder,
    /// and staying on it past the old 3 s dwell, starts no seed run: nothing
    /// is written to the repository cache, no seed line is traced, and no
    /// process is launched under the seed's label.
    @Test("selecting a board with a folder starts no fact seed run")
    func noSeedOnSelection() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)))
        let board = create(rig)
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })
        let launches = LaunchLabels()
        let token = ProcessRunner.addLaunchObserver { launches.append($0.label) }
        defer { ProcessRunner.removeLaunchObserver(token) }

        rig.manager.selectedSessionID = nil
        rig.manager.selectedSessionID = board.id.uuidString
        try await Task.sleep(nanoseconds: 4_000_000_000)

        let cached = (try? FileManager.default.contentsOfDirectory(atPath: rig.repos.path)) ?? []
        #expect(cached.isEmpty, "the repository cache stays empty: \(cached)")
        #expect(!rig.manager.seedLines.lines.contains { $0.contains("seed stored") })
        #expect(!launches.labels.contains("factstore"))
        #expect(!rig.manager.log.contains { $0.title.hasPrefix("Fact store") || $0.title.hasPrefix("Working memory seed") })
        #expect(rig.runner.requests.count == 1, "only the board's L1 write ran")
    }

    @Test("an existing board keeps its L1: opening it writes nothing")
    func existingBoardUntouched() async throws {
        let runner = BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed))
        let rig = try rig(runner)
        let board = create(rig)
        #expect(await eventually { runner.requests.count == 1 })
        #expect(await eventually { (try? rig.store.load(boardID: board.id))?.disk == Self.detailed })
        rig.manager.selectedSessionID = nil
        rig.manager.selectedSessionID = board.id.uuidString
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(runner.requests.count == 1)
    }

    @Test("the memory model picker decides the agent that writes it; a custom endpoint uses the board's agent")
    func planFromPicker() {
        let board = Board(name: "b", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID()))
        let codexBoard = Board(name: "x", cwd: "/r", target: .headless(agent: .codex, sessionID: UUID()))
        let followingHarness = VoiceTuningSettings(firstChunkCharacters: 40, workingMemoryModel: nil)
        #expect(ArchivistPlan.boardMemory(settings: followingHarness, board: board)?.harness == .claude)
        #expect(ArchivistPlan.boardMemory(settings: followingHarness, board: codexBoard)?.harness == .codex)
        #expect(ArchivistPlan.boardMemory(settings: followingHarness, board: codexBoard)?.model
                == ModelCatalog.Role.memoryManagerCodex)
    }

    // MARK: - Settings to experiment with (VOI-221 Task 15)

    @Test("the knowledge base effort setting reaches the first L1; Model default passes no flag")
    func effortFromSettings() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)), retrieval: true,
                          settings: VoiceTuningSettings(firstChunkCharacters: 40, knowledgeBaseEffort: "high"))
        try "struct Engine {}\n".write(toFile: rig.repo + "/Engine.swift", atomically: true, encoding: .utf8)
        _ = create(rig)
        #expect(await eventually {
            rig.runner.requests.contains { $0.prompt.hasPrefix(MemoryManagerPrompt.boardCreation) }
        })
        let firstL1 = try #require(rig.runner.requests.first { $0.prompt.hasPrefix(MemoryManagerPrompt.boardCreation) })
        let args = ArchivistAgentCLI.claudeArguments(firstL1)
        let flag = try #require(args.firstIndex(of: "--effort"))
        #expect(args[flag + 1] == "high")

        let board = Board(name: "b", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID()))
        let modelDefault = try #require(ArchivistPlan.boardMemory(settings: VoiceTuningSettings(firstChunkCharacters: 40, knowledgeBaseEffort: ""),
                                                                  board: board))
        #expect(modelDefault.effort == nil)
        let request = ArchivistRunRequest(harness: .claude, model: modelDefault.model, cwd: "/r", prompt: "p",
                                          schema: "{}", timeout: 1, effort: modelDefault.effort)
        #expect(!ArchivistAgentCLI.claudeArguments(request).contains("--effort"))
        #expect(ArchivistPlan.boardMemory(settings: VoiceTuningSettings(firstChunkCharacters: 40), board: board)?.effort == "low")
    }

    @Test("with the picker on Claude Sonnet 5, job records run on it")
    func recordsFollowPicker() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)), retrieval: true,
                          settings: VoiceTuningSettings(firstChunkCharacters: 40, workingMemoryModel: "claude-sonnet-5"))
        let board = create(rig)
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })

        let archivist = try #require(rig.manager.archivist)
        archivist.submit(BackgroundJobResult(boardID: board.id, jobID: "j1", brief: "brief", sessionID: "s1",
                                             repoPath: rig.repo, finishedAt: Date(timeIntervalSince1970: 1_000),
                                             content: .lookup(LookupAnswer(spoken: "answer", detail: "detail"))))
        #expect(await eventually { rig.archivistRunner.requests.contains { $0.schema == ArchivistOutput.jobSchemaJSON } })
        let record = try #require(rig.archivistRunner.requests.first { $0.schema == ArchivistOutput.jobSchemaJSON })
        #expect(record.model == "claude-sonnet-5")
        #expect(record.effort == "low")
    }

    /// VOI-221: the reduce runs alongside the first L1 and may save first
    /// (after its wait limit). A write that finds L1 moved past the version
    /// it read when it started saves nothing and says so.
    @Test("the first L1 write does not overwrite a newer L1 saved while it ran")
    func firstL1YieldsToNewerL1() throws {
        let store = FactStore(directory: try scratch("facts"), boardsDirectory: try scratch("boards"))
        let boardID = UUID()
        let detailed = Self.detailed
        let repo = try scratch("repo").path
        try "# Repo\n\nA project.".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        let writer = BoardMemoryWriter(store: store, runner: { _ in
            // The reduce saves its L1 while the write is out.
            _ = try? store.update(boardID: boardID, expectedVersion: 0) { $0.disk = "# From the reduce" }
            return BoardMemoryRunner.markdown(detailed)
        })
        let outcome = writer.write(boardID: boardID, repoPath: repo,
                                   plan: ArchivistPlan(harness: .claude, model: "claude-opus-5-5", repoPath: repo))
        #expect(outcome == .newerExists)
        #expect(try store.load(boardID: boardID)?.disk == "# From the reduce")
        #expect(BoardMemoryWriter.skippedLine(boardID: boardID)
                .contains("board memory write skipped: a newer L1 exists"))

        // With nothing saved meanwhile, the write lands.
        let other = UUID()
        let plain = BoardMemoryWriter(store: store, runner: { _ in BoardMemoryRunner.markdown(detailed) })
        #expect(plain.write(boardID: other, repoPath: repo,
                            plan: ArchivistPlan(harness: .claude, model: "claude-opus-5-5", repoPath: repo))
                == .written(characters: Self.detailed.count, version: 1))
        #expect(try store.load(boardID: other)?.disk == Self.detailed)
    }

    /// VOI-221 (R12): a lookup or an authoring upsert during the write moves
    /// L1's version but not its disk; the first L1 is saved anyway, over the
    /// new version, and the cache entry is kept.
    @Test("the first L1 write survives a cache-only write made while it ran")
    func firstL1SurvivesCacheWrite() throws {
        let store = FactStore(directory: try scratch("facts"), boardsDirectory: try scratch("boards"))
        let boardID = UUID()
        let detailed = Self.detailed
        let repo = try scratch("repo").path
        try "# Repo\n\nA project.".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        let writer = BoardMemoryWriter(store: store, runner: { _ in
            let entry = WorkingMemory.CacheEntry(id: "lookup-1", text: "A lookup started.", source: "lookup",
                                                 writtenAt: Date())
            _ = try? store.updateCache(boardID: boardID, upserts: [entry], removals: [], expectedVersion: 0)
            return BoardMemoryRunner.markdown(detailed)
        })
        let outcome = writer.write(boardID: boardID, repoPath: repo,
                                   plan: ArchivistPlan(harness: .claude, model: "claude-opus-5-5", repoPath: repo))
        #expect(outcome == .written(characters: detailed.count, version: 2))
        let memory = try #require(try store.load(boardID: boardID))
        #expect(memory.disk == detailed)
        #expect(memory.cache.map(\.id) == ["lookup-1"])
    }

    /// VOI-221 (R12): the first L1 yields only to a changed disk. A save
    /// that changed the cache and the author field but not the disk (a
    /// memory-manager pass before this fix, a job's cache entry) does not
    /// discard it.
    @Test("the first L1 write survives a save that changed only the cache and the author")
    func firstL1SurvivesCacheOnlyAuthorChange() throws {
        let store = FactStore(directory: try scratch("facts"), boardsDirectory: try scratch("boards"))
        let boardID = UUID()
        let detailed = Self.detailed
        let repo = try scratch("repo").path
        try "# Repo\n\nA project.".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        let writer = BoardMemoryWriter(store: store, runner: { _ in
            _ = try? store.update(boardID: boardID, expectedVersion: 0) { next in
                next.applyCache(upserts: [WorkingMemory.CacheEntry(id: "job-1", text: "A job finished.",
                                                                   source: "manager", writtenAt: Date())],
                                removals: [])
                next.producedByJob = "job-1"
            }
            return BoardMemoryRunner.markdown(detailed)
        })
        let outcome = writer.write(boardID: boardID, repoPath: repo,
                                   plan: ArchivistPlan(harness: .claude, model: "claude-opus-5-5", repoPath: repo))
        #expect(outcome == .written(characters: detailed.count, version: 2))
        let memory = try #require(try store.load(boardID: boardID))
        #expect(memory.disk == detailed)
        #expect(memory.cache.map(\.id) == ["job-1"])
        #expect(memory.producedByJob == BoardMemoryWriter.producedBy)
    }

    // MARK: - The overview belongs to RAG

    @Test("with RAG off no project-overview.md is written")
    func noOverviewWhenOff() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)), retrieval: false)
        let board = create(rig)
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(rig.archivistRunner.requests.isEmpty)
        #expect(try rig.documents.boardDocuments(boardID: board.id, kind: .overview).isEmpty)
    }

    /// VOI-221: only the repository map's reduce writes the overview; the
    /// manual "Rewrite project overview" action still does.
    @Test("with RAG on no overview is written at creation; Rewrite project overview writes one")
    func noOverviewAtCreationWhenOn() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)), retrieval: true)
        let board = create(rig)
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(rig.archivistRunner.requests.isEmpty)
        #expect(try rig.documents.boardDocuments(boardID: board.id, kind: .overview).isEmpty)
        rig.manager.rewriteProjectOverview(boardID: board.id)
        #expect(await eventually {
            ((try? rig.documents.boardDocuments(boardID: board.id, kind: .overview)) ?? []).count == 1
        })
    }

    // MARK: - An empty folder (VOI-221)

    private func createEmpty(_ rig: Rig) throws -> (Board, String) {
        let folder = try scratch("empty").path
        let board = rig.manager.createBoard(name: "e", cwd: folder,
                                            target: Board.headless(name: "e", cwd: folder, agent: .claude).target)
        return (board, folder)
    }

    private func creationRequests(_ runner: BoardMemoryRunner) -> Int {
        runner.requests.filter { $0.prompt.hasPrefix(MemoryManagerPrompt.boardCreation) }.count
    }

    /// Owner, 2026-09-29: a board on an empty folder ran the full first-L1
    /// agent and Talk waited for it. It gets a one-line L1 at once instead.
    @Test("an empty folder gets a one-line L1 at once, no agent run, no map, and Talk opens")
    func emptyFolderOpensTalkAtOnce() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)))
        let (board, _) = try createEmpty(rig)
        #expect(rig.manager.contextState(for: board.id) != .loading)
        #expect(rig.manager.boardMemoryLine(for: board.id) == nil)
        let memory = try #require(try rig.store.readMemoryRecord(boardID: board.id))
        #expect(memory.disk == BoardMemoryWriter.emptyFolderL1)
        #expect(memory.producedByJob == BoardMemoryWriter.emptyFolderProducedBy)
        #expect(rig.manager.seedLines.lines.contains { $0.contains("board memory: empty folder, written locally") })
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(rig.runner.requests.isEmpty, "neither the first-L1 agent nor a map module ran")
        #expect(rig.manager.kbLine(for: board.id) == nil)
    }

    @Test("a folder holding only hidden files counts as empty; a git repo with an untracked file does not")
    func hiddenOnlyFolderCountsAsEmpty() throws {
        let hidden = try scratch("hidden")
        try Data().write(to: hidden.appendingPathComponent(".DS_Store"))
        let git = hidden.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try "ref: refs/heads/main".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        #expect(BoardMemoryWriter.folderIsEmpty(hidden.path))

        #expect(BoardMemoryWriter.folderIsEmpty(try scratch("bare").path))

        let repo = try scratch("gitrepo")
        _ = ProjectDocuments.git(["init", "-q"], root: repo)
        #expect(BoardMemoryWriter.folderIsEmpty(repo.path), "a fresh repo with no files is empty")
        let nested = repo.appendingPathComponent("src/app", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try "print(1)".write(to: nested.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)
        #expect(!BoardMemoryWriter.folderIsEmpty(repo.path), "an untracked visible file makes it non-empty")
    }

    /// Every doubt errs to "not empty", so a folder with content never
    /// loses its knowledge base.
    @Test("a symlinked, unreadable, missing, deep or package-only folder is not empty")
    func doubtfulFoldersAreNotEmpty() throws {
        let fm = FileManager.default
        let target = try scratch("target")
        try "x".write(to: target.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let links = try scratch("links")
        let link = links.appendingPathComponent("board")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(!BoardMemoryWriter.folderIsEmpty(link.path), "symlinked root")

        let locked = try scratch("locked")
        try "x".write(to: locked.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(!BoardMemoryWriter.folderIsEmpty(locked.path), "unreadable root")

        #expect(!BoardMemoryWriter.folderIsEmpty(links.appendingPathComponent("missing").path), "missing path")

        let deep = try scratch("deep")
        let level3 = deep.appendingPathComponent("a/b/c", isDirectory: true)
        try fm.createDirectory(at: level3, withIntermediateDirectories: true)
        try "x".write(to: level3.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        #expect(!BoardMemoryWriter.folderIsEmpty(deep.path), "content at level 4")

        let packages = try scratch("packages")
        try fm.createDirectory(at: packages.appendingPathComponent("Tool.app/Contents", isDirectory: true),
                               withIntermediateDirectories: true)
        try "x".write(to: packages.appendingPathComponent("Tool.app/Contents/Info.plist"),
                      atomically: true, encoding: .utf8)
        #expect(!BoardMemoryWriter.folderIsEmpty(packages.path), "package only")
    }

    @Test("when files appear in an empty board's folder, opening the board runs the first-L1 write")
    func filesAppearLater() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)))
        let (board, folder) = try createEmpty(rig)
        #expect(try rig.store.readMemoryRecord(boardID: board.id)?.producedByJob
                == BoardMemoryWriter.emptyFolderProducedBy)
        try "# Notes\n\nA first note.".write(toFile: folder + "/notes.md", atomically: true, encoding: .utf8)
        rig.manager.boardOpened(board)
        #expect(await eventually { (try? rig.store.load(boardID: board.id))?.disk == Self.detailed })
        #expect(creationRequests(rig.runner) == 1)
        #expect(await eventually { rig.manager.contextState(for: board.id) == .ready })

        // Opened again with a written L1, nothing runs again.
        rig.manager.boardOpened(board)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(creationRequests(rig.runner) == 1)
    }

    /// VOI-221 (I3): the empty-folder marker survives a save after the board
    /// was spoken to. Boards saved before the fix have "voice turn" as the
    /// author over the one-line disk; the disk still marks them.
    @Test("an empty board spoken to before its files appeared still runs the first L1 when it opens")
    func filesAppearAfterTalking() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)))
        let (board, folder) = try createEmpty(rig)
        let before = try #require(try rig.store.readMemoryRecord(boardID: board.id))
        _ = try rig.store.update(boardID: board.id, expectedVersion: before.version) { next in
            next.applyCache(upserts: [WorkingMemory.CacheEntry(id: "turn-1", text: "They asked what to build.",
                                                               source: "manager", writtenAt: Date())],
                            removals: [])
            next.producedByJob = "voice turn"
        }
        try "# Notes\n\nA first note.".write(toFile: folder + "/notes.md", atomically: true, encoding: .utf8)
        rig.manager.boardOpened(board)
        #expect(await eventually { (try? rig.store.load(boardID: board.id))?.disk == Self.detailed })
        #expect(creationRequests(rig.runner) == 1)
    }

    /// Owner, 2026-11-03: the default workspace is a scratch folder; its
    /// boards never index, even with files in it.
    @Test("a board on the default workspace runs no L1 agent and no map, created or opened")
    func defaultWorkspaceIsNotIndexed() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)))
        rig.manager.defaultWorkspacePath = rig.repo
        let board = create(rig)
        rig.manager.boardOpened(board)
        #expect(rig.manager.contextState(for: board.id) != .loading)
        #expect(rig.manager.boardMemoryLine(for: board.id) == nil)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(rig.runner.requests.isEmpty, "neither the first-L1 agent nor a map module ran")
        #expect(rig.manager.kbLine(for: board.id) == nil)
    }

    @Test("an empty board opened while its folder is still empty runs nothing")
    func emptyFolderStaysLocal() async throws {
        let rig = try rig(BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed)))
        let (board, _) = try createEmpty(rig)
        rig.manager.boardOpened(board)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(rig.runner.requests.isEmpty)
        #expect(try rig.store.readMemoryRecord(boardID: board.id)?.disk == BoardMemoryWriter.emptyFolderL1)
    }

    @Test("a folder with one file still runs the first-L1 agent")
    func nonEmptyFolderUnchanged() async throws {
        let runner = BoardMemoryRunner(answer: BoardMemoryRunner.markdown(Self.detailed), gated: true)
        let rig = try rig(runner)
        let board = create(rig)
        #expect(rig.manager.contextState(for: board.id) == .loading)
        #expect(await eventually { creationRequests(runner) == 1 })
        runner.gate?.signal()
        #expect(await eventually { (try? rig.store.load(boardID: board.id))?.disk == Self.detailed })
        #expect(try rig.store.readMemoryRecord(boardID: board.id)?.producedByJob == BoardMemoryWriter.producedBy)
    }
}
