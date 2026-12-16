import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work

// Weighing and hashing a project reads only what changed.
struct KnowledgeBaseReadsTests {
    private static func dir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kb-reads-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func git(_ args: [String], in root: URL) {
        _ = Shell.run("/usr/bin/git", ["-C", root.path, "-c", "user.name=Test", "-c", "user.email=t@example.com",
                                       "-c", "commit.gpgsign=false"] + args)
    }

    private static func write(_ text: String, _ path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test("an unchanged file keeps its saved hash without being read; a changed one is hashed again")
    func unchangedFilesAreNotRead() throws {
        let root = try Self.dir()
        try Self.write("let a = 1\n", "a.swift", in: root)
        let first = KnowledgeBaseState.stamps(["a.swift"], root: root, reusing: [:])
        var saved = first
        saved["a.swift"]?.hash = "saved"

        #expect(KnowledgeBaseState.stamps(["a.swift"], root: root, reusing: saved)["a.swift"]?.hash == "saved")

        try Self.write("let a = 22\n", "a.swift", in: root)
        let again = KnowledgeBaseState.stamps(["a.swift"], root: root, reusing: saved)["a.swift"]
        #expect(again?.hash != "saved")
        #expect(again?.hash != first["a.swift"]?.hash)
    }

    @Test("a change is weighed from git and file sizes; untracked files outside the listing are never counted")
    func changeIsWeighedWithoutReading() throws {
        let root = try Self.dir()
        Self.git(["init", "-q"], in: root)
        try Self.write("one\n", "a.swift", in: root)
        Self.git(["add", "."], in: root)
        Self.git(["commit", "-q", "-m", "base"], in: root)
        let base = String(decoding: Shell.run("/usr/bin/git", ["-C", root.path, "rev-parse", "HEAD"]).stdout,
                          as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.write("one\ntwo\nthree\n", "a.swift", in: root)
        try Self.write(String(repeating: "x", count: 500), "b.swift", in: root)
        try Self.write("module.exports = 1\n", "node_modules/dep/index.js", in: root)
        try Self.write(String(repeating: "z", count: 10_000), "weights.bin", in: root)
        let listed = KnowledgeBaseState.stamps(["a.swift", "b.swift"], root: root, reusing: [:])

        let bytes = RepoOverlay.changedBytes(worktree: root.path, baseCommit: base, listed: listed)

        #expect(bytes == ["a.swift": 2 * KnowledgeBaseDecision.bytesPerLine, "b.swift": 500])
    }

    @Test("a fifth of the project's bytes changed calls for a full run; less patches")
    func fullRunIsDecidedInBytes() {
        var previous = KnowledgeBaseState()
        previous.head = "abc"
        previous.files = ["a.swift": "h"]
        previous.promptVersion = "v"
        previous.totalBytes = 10_000
        let changes = KnowledgeBaseChanges(added: [], modified: ["a.swift"], deleted: [])
        func reason(_ changed: Int) -> String? {
            KnowledgeBaseDecision.fullReason(previous: previous, trigger: "head.moved", promptVersion: "v",
                                             changes: changes, listedFiles: 100, changedBytes: changed,
                                             totalBytes: 10_000, oldPaths: ["a.swift"], newPaths: ["a.swift"])
        }
        #expect(reason(1_999) == nil)
        #expect(reason(2_000)?.hasPrefix("bytes.changed") == true)
    }
}
