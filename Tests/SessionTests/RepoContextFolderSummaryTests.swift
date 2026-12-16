import Foundation
import Testing
@testable import KnowledgeBase
@testable import Work

struct RepoContextFolderSummaryTests {
    private func gitRepo(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rc-\(UUID().uuidString)")
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        for args in [["init", "-q"], ["add", "-A"], ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "init"]] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = root
            try p.run(); p.waitUntilExit()
        }
        return root
    }

    @Test("the listing is the tracked files, so an ignored folder with thousands of files cannot crowd out the code")
    func trackedFilesOnly() throws {
        var files = ["README.md": "# R", ".gitignore": "junk/\n", "Sources/App/main.swift": "struct A {}\n"]
        for i in 0..<2_100 { files["junk/f\(i).txt"] = "x" }
        let root = try gitRepo(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try RepoContextReader.read(repoPath: root.path)
        #expect(context.files.contains("Sources/App/main.swift"))
        #expect(!context.files.contains { $0.hasPrefix("junk/") })
    }

    @Test("folders are summarised with counts and kinds, two levels deep, sorted")
    func summaryShape() {
        let lines = RepoContextReader.folderSummary([
            "README.md", "Sources/App/a.swift", "Sources/App/b.swift", "Sources/App/c.md",
            "Sources/Core/Deep/x.swift", "docs/plan.md",
        ])
        #expect(lines == [
            "./ — 1 file (md 1)",
            "Sources/App/ — 3 files (swift 2, md 1)",
            "Sources/Core/ — 1 file (swift 1)",
            "docs/ — 1 file (md 1)",
        ])
    }

    @Test("a folder that is not a git repository is walked, within the old bounds")
    func folderSummaryWithoutGit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rc-nogit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try "# R".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "n".write(to: root.appendingPathComponent("notes/a.md"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try RepoContextReader.read(repoPath: root.path)
        #expect(context.files.sorted() == ["README.md", "notes/a.md"])
    }

    @Test("the knowledge base inputs carry the README and the folders, and no commit history")
    func boardMemoryInputs() throws {
        let root = try gitRepo(["README.md": "# Readme text", "Sources/App/main.swift": "struct A {}\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let text = BoardMemoryWriter.inputs(repoPath: root.path)
        #expect(text.contains("# PROJECT (README and folders)"))
        #expect(text.contains("Sources/App/ — 1 file (swift 1)"))
        #expect(!text.contains("RECENT HISTORY"))
        #expect(!text.contains("FILE LISTING"))
    }
}
