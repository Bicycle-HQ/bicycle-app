import Foundation
import Testing
@testable import Base
@testable import Work

/// Architecture pack: the `docs` quick source reads the docs as claims, with
/// how fresh each one is.
@Suite(.serialized)
struct DocsFreshnessTests {

    static func repo() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("docs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        git(["init", "-q", "-b", "main"], url)
        return url
    }

    static func git(_ args: [String], _ folder: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.email=a@b", "-c", "user.name=t"] + args
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    static func commit(_ files: [String: String], _ folder: URL) throws {
        for (path, body) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
        }
        git(["add", "-A"], folder)
        git(["commit", "-q", "-m", "c"], folder)
    }

    @Test("a doc's freshness counts the code commits since it was edited")
    func docsFreshnessCountsCodeCommitsSince() throws {
        let folder = try Self.repo()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.commit(["README.md": "# App\nIt has a `Core` module.", "Core.swift": "struct Core {}"], folder)
        try Self.commit(["Core.swift": "struct Core { var a = 1 }"], folder)
        try Self.commit(["Core.swift": "struct Core { var a = 2 }"], folder)
        let docs = DocsFreshness.sources(root: folder.path)
        let readme = try #require(docs.first { $0.path == "README.md" })
        #expect(readme.codeCommitsSince == 2)
        #expect(readme.lastCommit != nil)
        #expect(readme.missingNames.isEmpty)
        let text = DocsFreshness.summary(root: folder.path, cap: 6_000)
        #expect(text.contains("README.md — last edited"))
        #expect(text.contains("2 code commits since"))
    }

    @Test("names a doc gives that the code does not have are flagged")
    func docsFreshnessFlagsMissingNames() throws {
        let folder = try Self.repo()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.commit(["README.md": "Requests go through `RequestRouter` into `Core`.", "Core.swift": "struct Core {}"], folder)
        let readme = try #require(DocsFreshness.sources(root: folder.path).first)
        #expect(readme.missingNames == ["RequestRouter"])
        #expect(DocsFreshness.summary(root: folder.path, cap: 6_000).contains("names not found: RequestRouter"))
    }

    @Test("a doc whose names are all in the code flags none, even when git grep would find nothing else")
    func allNamesFoundFlagsNone() throws {
        let folder = try Self.repo()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.commit(["README.md": "See `Core` and `Engine`.", "Core.swift": "struct Core {}\nstruct Engine {}"], folder)
        let readme = try #require(DocsFreshness.sources(root: folder.path).first)
        #expect(readme.missingNames.isEmpty)
    }

    @Test("a doc's names are matched against tracked code only: an untracked file does not count")
    func untrackedCodeDoesNotCount() throws {
        let folder = try Self.repo()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.commit(["README.md": "Requests go through `RequestRouter`.", "Core.swift": "struct Core {}"], folder)
        try "struct RequestRouter {}".write(to: folder.appendingPathComponent("Scratch.swift"), atomically: true, encoding: .utf8)
        let readme = try #require(DocsFreshness.sources(root: folder.path).first)
        #expect(readme.missingNames == ["RequestRouter"])
    }

    @Test("the docs of this repository are read in a few seconds, not tens of seconds")
    func thisRepositoryIsFast() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().path
        let start = Date()
        _ = DocsFreshness.summary(root: root, cap: 6_000)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test("a repo with no docs gives an empty summary")
    func noDocsYieldsEmptySummary() throws {
        let folder = try Self.repo()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.commit(["main.swift": "print(1)"], folder)
        #expect(DocsFreshness.summary(root: folder.path, cap: 6_000).isEmpty)
    }
}
