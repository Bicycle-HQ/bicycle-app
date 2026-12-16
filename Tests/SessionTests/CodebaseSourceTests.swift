import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import Work

/// Architecture pack: the codebase in a board's folder becomes the board's
/// `codebaseInPlay`.
@Suite(.serialized)
struct CodebaseSourceTests {

    static func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("codebase-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    static func shell(_ args: [String], in folder: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    @Test("a git folder becomes the board's codebase in play")
    func codebaseInPlayFromGitFolder() throws {
        let folder = try Self.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        Self.shell(["init", "-q", "-b", "main"], in: folder)
        Self.shell(["-c", "user.email=a@b", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"], in: folder)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".entire"), withIntermediateDirectories: true)
        let source = try #require(CodebaseReader.read(folder: folder.path))
        #expect(source.root.hasSuffix(folder.lastPathComponent))
        #expect(source.branch == "main")
        #expect(source.head?.isEmpty == false)
        #expect(source.hasEntire)
        #expect(source.briefLine.contains("Code graph: entire."))

        let board = UUID()
        CodebaseSourceStore.shared.set(source, board: board)
        defer { CodebaseSourceStore.shared.set(nil, board: board) }
        var state = Decide.BoardState()
        AppBoardStateProvider.addSkillIsland(&state, boardID: board, objects: [])
        #expect(state.codebaseInPlay == "codebase:" + source.root)
    }

    @Test("a folder that is not a git repo has no codebase")
    func noCodebaseForNonGitFolder() throws {
        let folder = try Self.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(CodebaseReader.read(folder: folder.path) == nil)
        var state = Decide.BoardState()
        AppBoardStateProvider.addSkillIsland(&state, boardID: UUID(), objects: [])
        #expect(state.codebaseInPlay == nil)
    }

    @Test("the codebase key is stable for one root")
    func codebaseKeyStable() {
        let a = CodebaseSource(root: "/tmp/repo", branch: "main", head: "abc", hasEntire: false)
        let b = CodebaseSource(root: "/tmp/repo", branch: "dev", head: "def", hasEntire: true)
        #expect(a.subjectKey == b.subjectKey)
        #expect(a.subjectKey == CodebaseSource.subjectKey(root: "/tmp/repo"))
        #expect(a.name == "repo")
    }
}
