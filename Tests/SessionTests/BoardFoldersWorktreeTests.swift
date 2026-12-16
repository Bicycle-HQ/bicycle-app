import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work

// A linked worktree's boards are listed under the repository's folder.

struct BoardFoldersWorktreeTests {
    @Test func aWorktreeIsListedUnderItsMainCheckout() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString)").path
        let repo = root + "/app"
        let worktree = repo + "/.claude/worktrees/fix"
        try fm.createDirectory(atPath: repo + "/.git/worktrees/fix", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        try "gitdir: \(repo)/.git/worktrees/fix\n".write(toFile: worktree + "/.git", atomically: true, encoding: .utf8)

        #expect(BoardFolders.sidebarFolder(worktree) == RepoIdentity.folderKey(repo))
        #expect(BoardFolders.sidebarFolder(repo) == RepoIdentity.folderKey(repo))
    }

    @Test func aPlainFolderIsItsOwn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plain-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        #expect(BoardFolders.sidebarFolder(folder) == RepoIdentity.folderKey(folder))
    }
}
