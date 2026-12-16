import Foundation
import Testing
@testable import Runtime

// Repo-level knowledge base §1: one repository is one key, whichever
// checkout or linked worktree a board is opened on; each worktree also has
// its own key. Every test builds throwaway repos with /usr/bin/git.
@Suite("RepoIdentity")
struct RepoIdentityTests {

    // MARK: - Helpers

    private static let gitEnvironment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        env["GIT_AUTHOR_NAME"] = "Test"
        env["GIT_AUTHOR_EMAIL"] = "test@example.com"
        env["GIT_COMMITTER_NAME"] = "Test"
        env["GIT_COMMITTER_EMAIL"] = "test@example.com"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        return env
    }()

    @discardableResult
    private func git(_ arguments: [String], in folder: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder.path] + arguments
        process.environment = Self.gitEnvironment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(arguments) failed")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoIdentityTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A repo with one commit on `branch`.
    private func makeRepo(at url: URL, branch: String = "main") throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", branch], in: url)
        try "hello\n".write(to: url.appendingPathComponent("README"), atomically: true, encoding: .utf8)
        try git(["add", "README"], in: url)
        try git(["commit", "-q", "-m", "first"], in: url)
    }

    // MARK: - Tests

    @Test func mainCheckoutAndLinkedWorktreeShareRepoID() throws {
        let root = try tempFolder()
        let main = root.appendingPathComponent("main")
        try makeRepo(at: main)
        let linked = root.appendingPathComponent("linked")
        try git(["worktree", "add", "-q", "-b", "feature", linked.path], in: main)

        let a = RepoIdentity.resolve(folder: main.path)
        let b = RepoIdentity.resolve(folder: linked.path)
        #expect(a.isGit && b.isGit)
        #expect(a.repoKey == b.repoKey)
        #expect(a.repoID == b.repoID)
        #expect(a.repoID.count == 16)
        #expect(a.repoKey.hasSuffix("/main/.git"))
    }

    @Test func worktreeIDsDiffer() throws {
        let root = try tempFolder()
        let main = root.appendingPathComponent("main")
        try makeRepo(at: main)
        let linked = root.appendingPathComponent("linked")
        try git(["worktree", "add", "-q", "-b", "feature", linked.path], in: main)

        let a = RepoIdentity.resolve(folder: main.path)
        let b = RepoIdentity.resolve(folder: linked.path)
        #expect(a.worktreeID != nil && b.worktreeID != nil)
        #expect(a.worktreeID != b.worktreeID)
        #expect(a.worktreeKey != b.worktreeKey)
        #expect(a.worktreeID?.count == 16)
    }

    @Test func twoClonesOfSameRemoteDiffer() throws {
        let root = try tempFolder()
        let origin = root.appendingPathComponent("origin")
        try makeRepo(at: origin)
        try git(["clone", "-q", origin.path, "one"], in: root)
        try git(["clone", "-q", origin.path, "two"], in: root)

        let one = RepoIdentity.resolve(folder: root.appendingPathComponent("one").path)
        let two = RepoIdentity.resolve(folder: root.appendingPathComponent("two").path)
        #expect(one.repoID != two.repoID)
        #expect(one.originURL != nil)
        #expect(one.originURL == two.originURL)
    }

    @Test func nonGitFallsBackToFolder() throws {
        let plain = try tempFolder()
        let id = RepoIdentity.resolve(folder: plain.path)
        #expect(!id.isGit)
        #expect(id.repoKey == RepoIdentity.folderKey(plain.path))
        #expect(id.worktreeKey == nil && id.worktreeID == nil)
        #expect(id.repoID.count == 16)

        // A repository with no commit is treated the same way.
        let empty = try tempFolder()
        try git(["init", "-q"], in: empty)
        let none = RepoIdentity.resolve(folder: empty.path)
        #expect(!none.isGit)
        #expect(none.repoKey == RepoIdentity.folderKey(empty.path))
        #expect(none.worktreeID == nil)
    }

    @Test func submoduleIsItsOwnRepo() throws {
        let root = try tempFolder()
        let lib = root.appendingPathComponent("lib")
        try makeRepo(at: lib)
        let app = root.appendingPathComponent("app")
        try makeRepo(at: app)
        try git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", lib.path, "vendor/lib"], in: app)
        try git(["commit", "-q", "-m", "add submodule"], in: app)

        let outer = RepoIdentity.resolve(folder: app.path)
        let inner = RepoIdentity.resolve(folder: app.appendingPathComponent("vendor/lib").path)
        #expect(inner.isGit)
        #expect(inner.repoID != outer.repoID)
        #expect(inner.repoID != RepoIdentity.resolve(folder: lib.path).repoID)
    }

    @Test func symlinkedFolderResolves() throws {
        let root = try tempFolder()
        let repo = root.appendingPathComponent("repo")
        try makeRepo(at: repo)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)

        let real = RepoIdentity.resolve(folder: repo.path)
        let viaLink = RepoIdentity.resolve(folder: link.path)
        #expect(real.repoID == viaLink.repoID)
        #expect(real.worktreeID == viaLink.worktreeID)

        let plain = root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let plainLink = root.appendingPathComponent("plainlink")
        try FileManager.default.createSymbolicLink(at: plainLink, withDestinationURL: plain)
        #expect(RepoIdentity.resolve(folder: plain.path).repoID
                == RepoIdentity.resolve(folder: plainLink.path).repoID)
    }

    @Test func defaultBranchPrefersOriginHEAD() throws {
        let root = try tempFolder()
        let origin = root.appendingPathComponent("origin")
        try makeRepo(at: origin, branch: "trunk")
        try git(["clone", "-q", origin.path, "clone"], in: root)
        let clone = root.appendingPathComponent("clone")
        // A local `main` exists too; origin/HEAD must still win.
        try git(["branch", "main"], in: clone)
        #expect(RepoIdentity.resolve(folder: clone.path).defaultBranchRef == "refs/remotes/origin/trunk")

        // Without a remote: local main, then master, then HEAD.
        let local = root.appendingPathComponent("local")
        try makeRepo(at: local, branch: "dev")
        #expect(RepoIdentity.resolve(folder: local.path).defaultBranchRef == "refs/heads/dev")
        try git(["branch", "master"], in: local)
        #expect(RepoIdentity.resolve(folder: local.path).defaultBranchRef == "refs/heads/master")
        try git(["branch", "main"], in: local)
        #expect(RepoIdentity.resolve(folder: local.path).defaultBranchRef == "refs/heads/main")
    }
}
