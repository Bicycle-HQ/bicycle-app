import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work
@testable import KnowledgeBase
@testable import JournalKit

// A repo base and each worktree overlay have deterministic IDs under `~/.canvas-mac/repos/<id>/`, never removed with a board.

struct RepoKnowledgeBaseTests {
    static let repoID = "0123456789abcdef"
    static let worktreeID = "fedcba9876543210"

    static func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("repo-kb-\(UUID().uuidString)", isDirectory: true)
    }

    static func archivist(_ root: URL, journal: Journal, trace: TraceLines = TraceLines()) -> Archivist {
        Archivist(
            enabled: { true },
            plan: { _ in ArchivistPlan(harness: .claude, model: "kb-model", repoPath: nil) },
            documents: journal, index: nil,
            runner: { _ in .failure(.launchFailed("the archivist is not under test")) },
            directory: root.appendingPathComponent("boards", isDirectory: true),
            reposDirectory: root.appendingPathComponent("repos", isDirectory: true),
            trace: { trace.append($0) })
    }

    @Test("owner IDs are deterministic UUIDv5 values, distinct for base and each overlay")
    func ownerIDsAreStable() {
        let repos = Self.scratch()
        defer { try? FileManager.default.removeItem(at: repos) }
        let base = RepoKnowledgeBase.baseOwnerID(repoID: Self.repoID, in: repos)
        #expect(base == RepoKnowledgeBase.baseOwnerID(repoID: Self.repoID, in: repos))
        #expect(base != RepoKnowledgeBase.baseOwnerID(repoID: "ffffffffffffffff", in: repos))
        let overlay = RepoKnowledgeBase.overlayOwnerID(repoID: Self.repoID, worktreeID: Self.worktreeID, in: repos)
        #expect(overlay == RepoKnowledgeBase.overlayOwnerID(repoID: Self.repoID, worktreeID: Self.worktreeID, in: repos))
        #expect(overlay != base)
        #expect(overlay != RepoKnowledgeBase.overlayOwnerID(repoID: Self.repoID, worktreeID: "0000000000000000", in: repos))
        // Version 5, RFC 4122 variant.
        let bytes = withUnsafeBytes(of: base.uuid) { Array($0) }
        #expect(bytes[6] >> 4 == 5)
        #expect(bytes[8] & 0xC0 == 0x80)
    }

    @Test("base and overlay folders sit under repos/<id>/")
    func baseAndOverlayDirectories() {
        let repos = URL(fileURLWithPath: "/tmp/home/.canvas-mac/repos", isDirectory: true)
        #expect(RepoKnowledgeBase.baseDirectory(repoID: Self.repoID, in: repos).path
            == "/tmp/home/.canvas-mac/repos/\(Self.repoID)/base")
        #expect(RepoKnowledgeBase.overlayDirectory(repoID: Self.repoID, worktreeID: Self.worktreeID, in: repos).path
            == "/tmp/home/.canvas-mac/repos/\(Self.repoID)/overlays/\(Self.worktreeID)")
        let home = Self.scratch()
        SupportDirectories.homeOverride = home
        defer { SupportDirectories.homeOverride = nil }
        #expect(SupportDirectories.reposDirectory.path == home.appendingPathComponent(".canvas-mac/repos").path)
    }

    @Test("a document saved under the base owner lands under repos/, not boards/")
    func savingUnderBaseOwnerWritesUnderRepos() throws {
        let root = Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try Journal.inMemory()
        let archivist = Self.archivist(root, journal: journal)
        let owner = RepoKnowledgeBase.baseOwnerID(repoID: Self.repoID, in: archivist.reposDirectory)
        let now = Date()
        archivist.save(BoardDocument(boardID: owner, docID: "core", kind: .subsystem, title: "Core",
                                     markdown: "# Core", jobID: nil, createdAt: now, updatedAt: now))

        let expected = root.appendingPathComponent("repos/\(Self.repoID)/base/subsystems/core.md")
        #expect(FileManager.default.fileExists(atPath: expected.path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("boards").path))
        #expect(archivist.ownerDirectory(ownerID: owner).path
            == root.appendingPathComponent("repos/\(Self.repoID)/base").path)
        #expect(try journal.boardDocuments(boardID: owner, kind: .subsystem).map(\.docID) == ["core"])
        let board = UUID()
        #expect(archivist.ownerDirectory(ownerID: board) == archivist.boardDirectory(boardID: board))
    }

    @Test("removeBoardFiles never removes anything under repos/")
    func removeBoardFilesNeverTouchesRepos() throws {
        let root = Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = TraceLines()
        let archivist = Self.archivist(root, journal: try Journal.inMemory(), trace: trace)
        let owner = RepoKnowledgeBase.overlayOwnerID(repoID: Self.repoID, worktreeID: Self.worktreeID,
                                                     in: archivist.reposDirectory)
        let folder = archivist.ownerDirectory(ownerID: owner)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        #expect(archivist.removeBoardFiles(boardID: owner) == false)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(trace.lines.contains { $0.contains("repos/") && $0.contains("not removed") })

        let board = UUID()
        try FileManager.default.createDirectory(at: archivist.boardDirectory(boardID: board),
                                                withIntermediateDirectories: true)
        #expect(archivist.removeBoardFiles(boardID: board))
    }

    @Test("repo.json round-trips, and a sparse file decodes with defaults")
    func repoRecordRoundTripsAndDefaults() throws {
        let repos = Self.scratch()
        defer { try? FileManager.default.removeItem(at: repos) }
        let record = RepoRecord(
            repoKey: "/p/repo/.git", originURL: "git@github.com:a/b.git",
            defaultBranchRef: "refs/remotes/origin/main", foldersSeen: ["/p/repo", "/p/wt"],
            lastBaseRunAt: Date(timeIntervalSince1970: 1_000_000),
            producer: RepoRecord.Producer(harness: "claude", model: "opus", effort: "high", route: nil))
        try RepoKnowledgeBase.writeRecord(record, repoID: Self.repoID, in: repos)
        #expect(FileManager.default.fileExists(
            atPath: repos.appendingPathComponent("\(Self.repoID)/repo.json").path))
        #expect(RepoKnowledgeBase.readRecord(repoID: Self.repoID, in: repos) == record)
        #expect(RepoKnowledgeBase.readRecord(repoID: "missing", in: repos) == nil)

        let sparse = try JSONDecoder().decode(RepoRecord.self, from: Data(#"{"repoKey":"/k"}"#.utf8))
        #expect(sparse == RepoRecord(repoKey: "/k"))
        #expect(sparse.foldersSeen.isEmpty && sparse.producer == nil && sparse.lastBaseRunAt == nil)
    }

    @Test("the owner registry is read back from repos/owners.json after a restart")
    func registryPersistsAcrossProcesses() throws {
        let repos = Self.scratch()
        defer { try? FileManager.default.removeItem(at: repos) }
        let owner = RepoKnowledgeBase.overlayOwnerID(repoID: Self.repoID, worktreeID: Self.worktreeID, in: repos)
        #expect(FileManager.default.fileExists(atPath: repos.appendingPathComponent("owners.json").path))
        RepoKnowledgeBase.resetInMemoryRegistry()
        #expect(RepoKnowledgeBase.registeredFolder(ownerID: owner, in: repos)?.path
            == repos.appendingPathComponent("\(Self.repoID)/overlays/\(Self.worktreeID)").path)
        #expect(RepoKnowledgeBase.registeredFolder(ownerID: UUID(), in: repos) == nil)
    }

    @Test("removeBoardFiles refuses a repo owner after a restart, before its ID is computed again")
    func removeBoardFilesRefusesRepoOwnerAfterRestart() throws {
        let root = Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let repos = root.appendingPathComponent("repos", isDirectory: true)
        let owner = RepoKnowledgeBase.baseOwnerID(repoID: Self.repoID, in: repos)
        RepoKnowledgeBase.resetInMemoryRegistry()
        let archivist = Self.archivist(root, journal: try Journal.inMemory())
        let folder = repos.appendingPathComponent("\(Self.repoID)/base", isDirectory: true)
        #expect(archivist.ownerDirectory(ownerID: owner).path == folder.path)
        // A stray boards/<owner> folder must not be removed either.
        try FileManager.default.createDirectory(at: archivist.boardDirectory(boardID: owner),
                                                withIntermediateDirectories: true)
        #expect(archivist.removeBoardFiles(boardID: owner) == false)
        #expect(FileManager.default.fileExists(atPath: archivist.boardDirectory(boardID: owner).path))
    }
}
