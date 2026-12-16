import Foundation
import Testing
@testable import Work

/// The upward `.git` search ends at `/` (the 2026-10-27 40 GB spike).
struct EntireEnablerTests {

    @Test func aFolderOutsideAnyRepositoryReturnsFalse() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("entire-enabler-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!EntireEnabler.isInsideGitRepository(folder.path))
    }

    @Test func theRootItselfReturnsFalse() {
        #expect(!EntireEnabler.isInsideGitRepository("/"))
    }

    @Test func aNestedFolderInARepositoryReturnsTrue() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("entire-enabler-\(UUID().uuidString)")
        let nested = root.appendingPathComponent("a/b")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(EntireEnabler.isInsideGitRepository(nested.path))
    }
}
