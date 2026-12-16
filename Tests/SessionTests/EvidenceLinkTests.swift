import Foundation
import Testing
@testable import Base
@testable import Stage

// VOI-133: an island's Evidence line posts `open_evidence` with the path as
// the model wrote it. `EvidenceLink` decides what that path names on disk and
// whether the board may open it; the NSWorkspace call stays in CanvasMac.

private func evidence(_ path: String) -> IslandAction {
    let json = try! JSONSerialization.data(withJSONObject: ["path": path])
    return IslandAction(actionType: "open_evidence", paramsJSON: String(decoding: json, as: UTF8.self), message: "")
}

/// A board directory with one real file in it, and a sibling directory whose
/// name starts with the board's, for the prefix check.
private func makeBoard() throws -> (cwd: String, file: String, sibling: String) {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("EvidenceLinkTests-\(UUID().uuidString)")
        .resolvingSymlinksInPath()
    let repo = base.appendingPathComponent("repo")
    let sources = repo.appendingPathComponent("Sources/App")
    try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
    let file = sources.appendingPathComponent("Loader.swift")
    try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)
    let sibling = base.appendingPathComponent("repo-other")
    try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
    let secret = sibling.appendingPathComponent("secret.txt")
    try "no\n".write(to: secret, atomically: true, encoding: .utf8)
    return (repo.path, file.path, secret.path)
}

@Suite("EvidenceLink")
struct EvidenceLinkTests {

    @Test("any other action is not evidence")
    func otherActionsAreNotEvidence() {
        let action = IslandAction(actionType: "continue_conversation", paramsJSON: "{}", message: "why:s1")
        #expect(EvidenceLink.resolve(action: action, cwd: "/tmp") == nil)
    }

    @Test("a :line or :a-b suffix is stripped, and nothing else")
    func stripsLineSuffix() {
        #expect(EvidenceLink.stripLineSuffix("Sources/App/Loader.swift:40") == "Sources/App/Loader.swift")
        #expect(EvidenceLink.stripLineSuffix("Sources/App/Loader.swift:40-58") == "Sources/App/Loader.swift")
        #expect(EvidenceLink.stripLineSuffix("README.md") == "README.md")
        #expect(EvidenceLink.stripLineSuffix("notes:draft.md") == "notes:draft.md")
    }

    @Test("the same suffix read as a line range")
    func readsLineRange() {
        #expect(EvidenceLink.lineRange("README.md") == nil)
        #expect(EvidenceLink.lineRange("Sources/App/Loader.swift:40") == 40...40)
        #expect(EvidenceLink.lineRange("Sources/App/Loader.swift:40-58") == 40...58)
        // The same rule `stripLineSuffix` uses: a colon in a name is a name.
        #expect(EvidenceLink.lineRange("notes:draft.md") == nil)
        // A range written backwards is still a place to land, not a failure.
        #expect(EvidenceLink.lineRange("Sources/App/Loader.swift:58-40") == 40...58)
        #expect(EvidenceLink.lineRange("Sources/App/Loader.swift:0") == nil)
    }

    @Test("a relative path with a line range opens the file under the board's cwd")
    func relativePathOpens() throws {
        let board = try makeBoard()
        let resolution = EvidenceLink.resolve(action: evidence("Sources/App/Loader.swift:40-58"), cwd: board.cwd)
        #expect(resolution == .open(path: board.file))
    }

    @Test("an absolute path inside the board's cwd opens")
    func absoluteInsideOpens() throws {
        let board = try makeBoard()
        let resolution = EvidenceLink.resolve(action: evidence(board.file + ":3"), cwd: board.cwd)
        #expect(resolution == .open(path: board.file))
    }

    @Test("a path that climbs out of the board's cwd is refused")
    func climbingOutIsRefused() throws {
        let board = try makeBoard()
        let given = "../repo-other/secret.txt"
        let resolution = EvidenceLink.resolve(action: evidence(given), cwd: board.cwd)
        #expect(resolution == .refused(given: given, reason: "outside the board's directory"))
    }

    @Test("a sibling directory that only shares the cwd's name as a prefix is refused")
    func prefixSiblingIsRefused() throws {
        let board = try makeBoard()
        let resolution = EvidenceLink.resolve(action: evidence(board.sibling), cwd: board.cwd)
        #expect(resolution == .refused(given: board.sibling, reason: "outside the board's directory"))
    }

    @Test("a missing file, a missing path and a board with no cwd are refused")
    func missingThingsAreRefused() throws {
        let board = try makeBoard()
        #expect(
            EvidenceLink.resolve(action: evidence("Sources/App/Gone.swift:1"), cwd: board.cwd)
                == .refused(given: "Sources/App/Gone.swift:1", reason: "no such file")
        )
        let noPath = IslandAction(actionType: "open_evidence", paramsJSON: "{}", message: "")
        #expect(EvidenceLink.resolve(action: noPath, cwd: board.cwd) == .refused(given: "", reason: "no path"))
        #expect(
            EvidenceLink.resolve(action: evidence("Sources/App/Loader.swift"), cwd: nil)
                == .refused(given: "Sources/App/Loader.swift", reason: "the board has no directory")
        )
    }
}
