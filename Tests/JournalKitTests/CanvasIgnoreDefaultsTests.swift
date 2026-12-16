import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Work

// A board on a folder with no `.canvasignore` gets one listing the test, secret and dependency paths present. An existing file is left alone.

struct CanvasIgnoreDefaultsTests {
    /// A test folder, a Go test file, an env file and dependencies, beside ordinary source.
    static func fixture(git: Bool) throws -> URL {
        try ProjectDocumentIndexTests.fixture([
            "Tests/AppTests/AppTests.swift": "struct AppTests {}\n",
            "src/foo_test.go": "package src\n",
            "src/foo.go": "package src\nfunc Foo() {}\n",
            ".env": "SECRET=1\n",
            "node_modules/pkg/index.js": "module.exports = 1\n",
            "README.md": "# Fixture\n",
        ], git: git)
    }

    /// The pattern lines of a `.canvasignore`, without comments or blanks.
    static func patternLines(_ text: String) -> [String] {
        text.split(separator: "\n").map(String.init).filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    @Test("a folder with no .canvasignore gets one listing exactly the kinds present")
    func writesPresentKinds() throws {
        let root = try Self.fixture(git: false)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(CanvasIgnoreDefaults.ensure(folder: root.path) == .written(patterns: 4))
        let text = try String(contentsOf: root.appendingPathComponent(".canvasignore"), encoding: .utf8)
        #expect(Self.patternLines(text) == ["Tests/", "*_test.*", ".env", "node_modules/"])
        #expect(text.hasPrefix("# Canvas created this file."))
        // Nothing on disk changed.
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("src/foo_test.go").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".env").path))
    }

    @Test("a test-named folder that holds no source code, such as a folder of design specs, is not listed")
    func docsOnlyTestFolderIsKept() throws {
        let root = try ProjectDocumentIndexTests.fixture([
            "docs/specs/design.md": "# Design\n",
            "spec/app_spec.rb": "describe 'app' do\nend\n",
            "src/app.rb": "class App; end\n",
        ], git: false)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(CanvasIgnoreDefaults.patterns(in: root) == ["spec/"])
    }

    @Test("an existing .canvasignore is kept byte for byte")
    func keepsExistingFile() throws {
        let root = try Self.fixture(git: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = Data("# mine\r\nsrc/\n\n  \n".utf8)
        try existing.write(to: root.appendingPathComponent(".canvasignore"))

        #expect(CanvasIgnoreDefaults.ensure(folder: root.path) == .kept)
        #expect(try Data(contentsOf: root.appendingPathComponent(".canvasignore")) == existing)
    }

    @Test("the first index skips what the written file ignores, in a git repository and in a plain folder",
          arguments: [true, false])
    func firstIndexSkipsIgnored(git: Bool) throws {
        let root = try Self.fixture(git: git)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ProjectCode.paths(repoPath: root.path).contains("src/foo_test.go"), "before: the test file is code")

        _ = CanvasIgnoreDefaults.ensure(folder: root.path)

        #expect(ProjectCode.paths(repoPath: root.path) == ["src/foo.go"])
    }

    /// Manual read-only measurement: `CANVAS_IGNORE_MEASURE=<folder> swift test --filter CanvasIgnoreDefaultsTests`.
    /// Prints the patterns and the module count without and with them.
    @Test("measure the default patterns on a folder",
          .enabled(if: ProcessInfo.processInfo.environment["CANVAS_IGNORE_MEASURE"] != nil))
    func measure() throws {
        let folder = try #require(ProcessInfo.processInfo.environment["CANVAS_IGNORE_MEASURE"])
        let patterns = CanvasIgnoreDefaults.patterns(in: URL(fileURLWithPath: folder))
        let rules = CanvasIgnore.parse(CanvasIgnoreDefaults.text(patterns: patterns))
        let ignore = CanvasIgnore(files: [CanvasIgnore.File(folder: "", rules: rules)])
        let before = ProjectCode.paths(repoPath: folder)
        let after = before.filter { !ignore.isIgnored($0) }
        print("canvasignore measure folder=\(folder) patterns=\(patterns)")
        print("canvasignore measure files before=\(before.count) after=\(after.count)")
    }

    @Test("one rule names test folders and files")
    func testRule() {
        #expect(CanvasIgnoreDefaults.testFolderPattern("Tests") == "Tests/")
        #expect(CanvasIgnoreDefaults.testFolderPattern("__tests__") == "__tests__/")
        #expect(CanvasIgnoreDefaults.testFolderPattern("JournalKitTests") == "*Tests/")
        #expect(CanvasIgnoreDefaults.testFolderPattern("integrationtests") == "*tests/")
        #expect(CanvasIgnoreDefaults.testFolderPattern("latest") == nil)
        #expect(CanvasIgnoreDefaults.testFolderPattern("Sources") == nil)
        #expect(CanvasIgnoreDefaults.testFilePattern("foo_test.go") == "*_test.*")
        #expect(CanvasIgnoreDefaults.testFilePattern("app.spec.ts") == "*.spec.*")
        #expect(CanvasIgnoreDefaults.testFilePattern("test_app.py") == "test_*.py")
        #expect(CanvasIgnoreDefaults.testFilePattern("main.go") == nil)
    }
}
