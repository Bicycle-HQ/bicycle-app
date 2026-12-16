import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import TelemetryKit
@testable import Work
@testable import TestSupport

// Repo-level knowledge base, Task 8: SessionManager on the shared base.
// Deleting a board keeps the base, Talk holds base refreshes, tests keep
// the repos folder and the log in scratch, and Settings lists each base.
// Stub runner, temp folders, real git; no agent CLI runs.

/// Answers every archivist run (the first L1).
private final class KnowledgeRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ArchivistRunRequest] = []
    var requests: [ArchivistRunRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    var closure: ArchivistRunning {
        { [self] request in
            lock.lock(); recorded.append(request); lock.unlock()
            let answer = ["markdown": "Purpose: does its job.", "summary": "# Repo summary\n\nFrom the notes.",
                          "overview": "# Project overview\n\nThe project."]
            return .success(String(decoding: try! JSONSerialization.data(withJSONObject: answer), as: UTF8.self))
        }
    }
}

/// A `BoardDocumentStore` in memory.
private final class Rows: BoardDocumentStore, @unchecked Sendable {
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
@Suite("Repo-level knowledge base in SessionManager", .serialized)
struct RepoKnowledgeBaseWiringTests {
    private struct Rig {
        let manager: SessionManager
        let runner: KnowledgeRunner
        let rows: Rows
        let repos: URL
        let log: KnowledgeBaseLog
        let scratch: URL
        let cancelMap: MapCancelOnExit
        let map: KnowledgeBaseScheduler
    }

    private static func dir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kb-wiring-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func git(_ args: [String], in root: URL) throws {
        let result = Shell.run("/usr/bin/git", ["-C", root.path, "-c", "user.name=Test", "-c",
                                                "user.email=test@example.com", "-c", "commit.gpgsign=false"] + args)
        guard result.status == 0 else {
            throw NSError(domain: "git", code: Int(result.status),
                          userInfo: [NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")) failed"])
        }
    }

    /// Every git file older than the settle window, so no refresh waits for git.
    private static func settle(_ root: URL) {
        let old = Date().addingTimeInterval(-3_600)
        let files = FileManager.default
        guard let walk = files.enumerator(at: root.appendingPathComponent(".git"), includingPropertiesForKeys: nil)
        else { return }
        for case let url as URL in walk { try? files.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        try? files.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent(".git").path)
    }

    /// Three modules of four files, committed on `main`.
    private static func repo() throws -> URL {
        let root = try dir("repo")
        for folder in ["A", "B", "C"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder),
                                                    withIntermediateDirectories: true)
            for file in ["a", "b", "c", "d"] {
                try "struct \(folder)\(file.uppercased()) {}\n"
                    .write(to: root.appendingPathComponent("\(folder)/\(file).swift"), atomically: true, encoding: .utf8)
            }
        }
        try "# Repo\n".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "".write(to: root.appendingPathComponent(".canvasignore"), atomically: true, encoding: .utf8)
        try git(["init", "-q", "-b", "main"], in: root)
        try git(["add", "-A"], in: root)
        try git(["commit", "-q", "-m", "fixture"], in: root)
        settle(root)
        return root
    }

    private func rig(baseRunInterval: TimeInterval = KnowledgeBaseScheduler.defaultBaseRunInterval) throws -> Rig {
        let scratch = try Self.dir("rig")
        let store = FactStore(directory: scratch.appendingPathComponent("facts"),
                              boardsDirectory: scratch.appendingPathComponent("boards"))
        let repos = scratch.appendingPathComponent("repos", isDirectory: true)
        let log = KnowledgeBaseLog(root: scratch.appendingPathComponent("kb-log"))
        let runner = KnowledgeRunner()
        let rows = Rows()
        let wiring = WorkingMemoryWiring(
            config: { WorkingMemoryConfig(retrievalEnabled: false) },
            route: { _ in nil },
            project: { _ in "" },
            transcriptPath: { _, _ in nil },
            transport: UnusedModel(),
            boardDocuments: rows,
            archivistRunner: runner.closure,
            archivistDirectory: scratch.appendingPathComponent("archive"),
            boardMemoryPlan: { board in ArchivistPlan(harness: .claude, model: "kb", repoPath: board?.cwd) },
            boardMemoryRunner: runner.closure,
            reposDirectory: repos,
            knowledgeBaseLog: log,
            knowledgeBaseAgentAvailable: { _ in true },
            knowledgeBaseRunInterval: baseRunInterval
        )
        let manager = SessionManager(boardStore: BoardStore(directory: scratch.appendingPathComponent("store")),
                                     facts: FactStorePass(store: store, cache: MetadataCache(directory: scratch)),
                                     workingMemory: wiring, memoryStore: store)
        return Rig(manager: manager, runner: runner, rows: rows, repos: repos, log: log, scratch: scratch,
                   cancelMap: MapCancelOnExit(manager.kbScheduler), map: try #require(manager.kbScheduler))
    }

    private func create(_ rig: Rig, _ folder: URL) -> Board {
        rig.manager.createBoard(name: "b", cwd: folder.path,
                                target: Board.headless(name: "b", cwd: folder.path, agent: .claude).target)
    }

    private func drain(_ rig: Rig) async -> Bool {
        let map = rig.map
        // Board creation hands the map its work after the migration gate opens.
        try? await Task.sleep(nanoseconds: 300_000_000)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: map.drain(timeout: 30)) }
        }
    }

    private func events(_ rig: Rig, _ name: String) -> [[String: Any]] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rig.log.directory.path)) ?? []
        return names.sorted().flatMap { name -> [[String: Any]] in
            let data = FileManager.default.contents(atPath: rig.log.directory.appendingPathComponent(name).path) ?? Data()
            return data.split(separator: 0x0A).compactMap {
                try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
            }
        }.filter { $0["event"] as? String == name }
    }

    private func baseNotes(_ rig: Rig, _ root: URL) throws -> [String] {
        let owner = RepoKnowledgeBase.baseOwnerID(repoID: RepoIdentity.resolve(folder: root.path).repoID, in: rig.repos)
        return try rig.rows.boardDocuments(boardID: owner, kind: nil).map { "\($0.kind.rawValue)/\($0.docID)" }.sorted()
    }

    @Test("deleting a board keeps the repository's base")
    func deletingBoardKeepsBase() async throws {
        let root = try Self.repo()
        let rig = try rig()
        defer { [root, rig.scratch].forEach { try? FileManager.default.removeItem(at: $0) } }
        let board = create(rig, root)
        #expect(await drain(rig))
        let notes = try baseNotes(rig, root)
        #expect(!notes.isEmpty)
        rig.manager.deleteBoard(board)
        rig.manager.clearBoard(create(rig, root), memory: true)
        #expect(await drain(rig))
        #expect(try baseNotes(rig, root) == notes)
        let repoID = RepoIdentity.resolve(folder: root.path).repoID
        let owner = RepoKnowledgeBase.baseOwnerID(repoID: repoID, in: rig.repos)
        #expect(rig.map.loadKBState(owner: owner)?.head != nil)
        #expect(RepoKnowledgeBase.readRecord(repoID: repoID, in: rig.repos) != nil)
    }

    @Test("Talk open on a repository holds its base refresh; it runs when Talk closes")
    func talkDefersAndRunsOnClose() async throws {
        let root = try Self.repo()
        let rig = try rig(baseRunInterval: 0)
        defer { [root, rig.scratch].forEach { try? FileManager.default.removeItem(at: $0) } }
        let board = create(rig, root)
        #expect(await drain(rig))
        let repoID = RepoIdentity.resolve(folder: root.path).repoID
        func baseRuns() -> Int { events(rig, "run.start").filter { $0["scope"] as? String == "base" }.count }
        let before = baseRuns()

        await rig.manager.talkChanged(repoPath: root.path, open: true)
        #expect(rig.manager.isTalkOpen(repoID: repoID))
        try "struct AChanged {}\n".write(to: root.appendingPathComponent("A/a.swift"), atomically: true, encoding: .utf8)
        try Self.git(["commit", "-q", "-am", "change"], in: root)
        Self.settle(root)
        rig.manager.boardOpened(board)
        #expect(await drain(rig))
        // The main checkout's overlay may run meanwhile; the base does not.
        #expect(baseRuns() == before, "the base refresh is held while Talk is open")
        #expect(events(rig, "refresh.deferred").contains { $0["reason"] as? String == "debounce" })

        await rig.manager.talkChanged(repoPath: root.path, open: false)
        #expect(!rig.manager.isTalkOpen(repoID: repoID))
        #expect(await drain(rig))
        #expect(baseRuns() == before + 1, "the held refresh ran when Talk closed")
    }

    @Test("no test writes the real repos folder: a wiring with a scratch archive keeps repos and the log beside it")
    func noTestWritesRealRepos() async throws {
        let home = try Self.dir("home")
        SupportDirectories.homeOverride = home
        defer { SupportDirectories.homeOverride = nil }
        let scratch = try Self.dir("iso")
        let root = try Self.repo()
        defer { [home, scratch, root].forEach { try? FileManager.default.removeItem(at: $0) } }
        let runner = KnowledgeRunner()
        // Built as the older suites build it: no reposDirectory, no log.
        let wiring = WorkingMemoryWiring(
            config: { WorkingMemoryConfig(retrievalEnabled: false) },
            route: { _ in nil }, project: { _ in "" }, transcriptPath: { _, _ in nil },
            transport: UnusedModel(), boardDocuments: Rows(), archivistRunner: runner.closure,
            archivistDirectory: scratch.appendingPathComponent("archive"),
            boardMemoryPlan: { board in ArchivistPlan(harness: .claude, model: "kb", repoPath: board?.cwd) },
            boardMemoryRunner: runner.closure)
        let store = FactStore(directory: scratch.appendingPathComponent("facts"),
                              boardsDirectory: scratch.appendingPathComponent("boards"))
        let manager = SessionManager(boardStore: BoardStore(directory: scratch.appendingPathComponent("store")),
                                     facts: FactStorePass(store: store, cache: MetadataCache(directory: scratch)),
                                     workingMemory: wiring, memoryStore: store)
        let cancel = MapCancelOnExit(manager.kbScheduler)
        _ = manager.createBoard(name: "b", cwd: root.path,
                                target: Board.headless(name: "b", cwd: root.path, agent: .claude).target)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let map = try #require(manager.kbScheduler)
        _ = await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: map.drain(timeout: 30)) } }
        _ = cancel
        let files = FileManager.default
        #expect(!files.fileExists(atPath: SupportDirectories.reposDirectory.path), "nothing under the real repos folder")
        #expect(!files.fileExists(atPath: SupportDirectories.supportDirectory.appendingPathComponent("logs").path),
                "nothing in the real knowledge base log")
    }

    @Test("knowledgeBases lists each repository with a knowledge base, its name, model and latest run")
    func knowledgeBasesListsReposWithLatestRun() async throws {
        let root = try Self.repo()
        let rig = try rig()
        defer { [root, rig.scratch].forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(rig.manager.knowledgeBases().isEmpty)
        _ = create(rig, root)
        #expect(await drain(rig))
        let bases = rig.manager.knowledgeBases()
        #expect(bases.count == 1)
        let base = try #require(bases.first)
        #expect(base.repoID == RepoIdentity.resolve(folder: root.path).repoID)
        #expect(base.name == root.lastPathComponent)
        #expect(base.producer?.model == "kb")
        #expect(base.latestRun?.event == "run.end")
        let line = try #require(base.statusLine(now: Date()))
        #expect(line.hasPrefix("Indexed · "), "\(line)")
        #expect(line.hasSuffix(" · Board created"), "\(line)")
    }

    @Test("changing a repository's knowledge base model writes repo.json and logs model.changed, with no re-index")
    func modelChangeWritesProducerAndLogs() async throws {
        let root = try Self.repo()
        let rig = try rig()
        defer { [root, rig.scratch].forEach { try? FileManager.default.removeItem(at: $0) } }
        _ = create(rig, root)
        #expect(await drain(rig))
        let repoID = RepoIdentity.resolve(folder: root.path).repoID
        let before = rig.runner.requests.count
        let new = RepoRecord.Producer(harness: "codex", model: "sol", effort: "high", route: nil)
        rig.manager.setKnowledgeBaseModel(repoID: repoID, producer: new)
        #expect(RepoKnowledgeBase.readRecord(repoID: repoID, in: rig.repos)?.producer == new)
        let changed = events(rig, "model.changed")
        #expect(changed.count == 1)
        #expect(changed.first?["changedBy"] as? String == "settings")
        #expect((changed.first?["oldProducer"] as? [String: Any])?["model"] as? String == "kb")
        #expect((changed.first?["newProducer"] as? [String: Any])?["model"] as? String == "sol")
        #expect(await drain(rig))
        #expect(rig.runner.requests.count == before, "no re-index")
        rig.manager.setKnowledgeBaseModel(repoID: repoID, producer: new)
        #expect(events(rig, "model.changed").count == 1, "the same model logs nothing")
    }
}
